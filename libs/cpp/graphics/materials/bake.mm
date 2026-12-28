#include "baking/bake.hpp"

#import <Metal/MTLTexture.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <functional>
#include <limits>
#include <ranges>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "design.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"

using data::outcomes::each;
using graphics::materials::alike;
using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::Built;
using graphics::materials::Definition;
using graphics::materials::Domain;
using graphics::materials::Environment;
using graphics::materials::Forming_task;
using graphics::materials::holds_guide;
using graphics::materials::Host_object;
using graphics::materials::independent;
using graphics::materials::instanced;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::Output;
using graphics::materials::owner_of;
using graphics::materials::parts_of;
using graphics::materials::Plane;
using graphics::materials::Program;
using graphics::materials::Progress;
using graphics::materials::Range_request;
using graphics::materials::Recorder;
using graphics::materials::Seams;
using graphics::materials::shows;
using graphics::materials::Texels;
using graphics::materials::Tile;
using graphics::materials::tiles_in;
using graphics::materials::unchanged_stages;
using graphics::materials::validate_domain;
using graphics::materials::validate_program;
using graphics::materials::Window;
using graphics::scheduling::Argument;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_memory = 0.25F;
constexpr Texels largest_piece{.x = 2048, .y = 2048};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [VALIDATION]

auto validate_window(const material_bake& bake, const material_window& window, const Output& output) -> std::expected<void, Failure> {
    const auto& program = *bake.stages.program;
    const auto& library = *program.library;
    const auto& bounds = bake.domain.bounds;
    const auto planes = data::outcomes::borrowed(window.planes, window.plane_count);
    const auto target = output.size();
    const auto reduction = output.reduction;
    const bool inside = window.first.x < bounds.width && window.first.y < bounds.height && std::max(1UZ, target.width) <= (bounds.width - window.first.x) / reduction
                        && std::max(1UZ, target.height) <= (bounds.height - window.first.y) / reduction;
    std::vector<id<MTLTexture> _Nullable> outputs{output.rows};
    outputs.append_range(output.planes | std::views::transform(&Plane::texture));
    return graphics::scheduling::valid(
        {{.holds = planes.size() == window.plane_count && std::ranges::all_of(planes, std::bind_front(graphics::materials::states_lanes, std::cref(library))),
             .reason = "a plane needs a texture and up to four lanes its properties have, each with a finite range"},
            {.holds = inside && (output.rows != nil || !planes.empty()), .reason = "the output window and its source blocks must fit inside the domain"},
            {.holds = std::ranges::all_of(output.planes, [&](const Plane& plane) { return plane.writable(library, target); }),
                .reason = "every plane needs a writable texture on this device at the common output size"},
            {.holds = library.rows(output.rows, window.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, bake.inputs(), program.images), .reason = "the bake destinations overlap one another or a material input"}});
}

}

// --- [INSTANCES]

auto graphics::materials::owner_of(std::optional<const material_instance&> instance) -> Host_object {
    return instance ? Host_object{.object = instance->object, .instance = instance->instance, .face = instance->face} : Host_object{};
}

auto graphics::materials::instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<std::shared_ptr<const Program>, Failure> {
    const auto textures = instance ? data::outcomes::borrowed(instance->textures, instance->texture_count) : std::span<void* _Nullable const>{};
    const auto given = instance ? data::outcomes::borrowed(instance->given, instance->given_count) : std::span<const material_node>{};
    const auto& library = *program->library;
    const auto& surfaces = program->surfaces;
    const auto read = [&](Built built) {
        return each(std::views::concat(built.nodes, built.fields), std::bind_front(shows, std::cref(library))).transform([&] -> std::shared_ptr<const Program> {
            return std::make_shared<const Program>(library, std::move(built), program->backing);
        });
    };
    const auto made = [&] {
        return graphics::materials::composed(*library.catalog, surfaces, given)
            .transform_error([](Failure held) static { return held; })
            .transform([&](Built built) { return graphics::materials::textured(std::move(built), textures); })
            .and_then(read);
    };
    return textures.empty() && given.empty() ? std::expected<std::shared_ptr<const Program>, Failure>{program}
           : !textures.empty() && textures.size() != surfaces.images.size()
               ? failure(Cause::invalid, std::format("the instance gives {} textures for {} images", textures.size(), surfaces.images.size()))
               : made();
}

// --- [EDITS]

auto graphics::materials::holds_guide(const Definition& definition) -> bool {
    return holds(definition, [](const material_parameter& parameter) static { return parameter.kind == material_parameter_kind_guide; });
}

auto graphics::materials::unchanged_stages(const Program& earlier, const Program& later) -> std::size_t {
    const auto alike_until = [](const std::vector<Node>& held, const std::vector<Node>& wanted) static {
        return static_cast<std::size_t>(std::ranges::distance(held.begin(), std::ranges::mismatch(held, wanted, alike).in1));
    };
    const auto& [before, after] = std::tie(earlier.surfaces, later.surfaces);
    const auto follows = [&](const Node& node) {
        const auto definition = earlier.library->catalog->record(node.stage);
        return !node.made.controls.empty() || !definition || holds_guide(*definition);
    };
    const bool same = before.fields.size() == after.fields.size() && alike_until(before.fields, after.fields) == after.fields.size();
    const auto following = same ? before.nodes.size() : static_cast<std::size_t>(std::ranges::distance(before.nodes.begin(), std::ranges::find_if(before.nodes, follows)));
    const auto equal = std::min(alike_until(before.nodes, after.nodes), following);
    return before.graph.formed == after.graph.formed ? equal : std::min({equal, before.graph.formed, after.graph.formed});
}

// --- [VALIDATION]

auto graphics::materials::validate_program(const Program& program, const material_domain& domain) -> std::expected<void, Failure> {
    const auto& library = *program.library;
    const bool measures = program.measures("material_weathering", "material_shelter", "material_curvature", "material_edge");
    return graphics::scheduling::valid(
        {{.holds = library.state_size > 0U, .reason = "the shader libraries lack the buffer layout of a required bake kernel"},
            {.holds = !measures || (domain.placement.texel > 0.0F && std::max(domain.width, domain.height) <= library.longest_side()),
                .reason = "a stage measures the relief around a point, so the domain states its meters per texel and fits the textures of this device"}});
}

auto graphics::materials::validate_domain(const Library& library, const material_domain& domain, const material_environment& environment) -> std::expected<void, Failure> {
    const auto& passes = environment.passes;
    const auto* const outline = passes.outline;
    const auto supplies = data::outcomes::borrowed(environment.supplies, environment.supply_count);
    const std::array inputs{borrowed(passes.ground), borrowed(passes.runoff), borrowed(passes.rainfall), borrowed(passes.hardness)};
    const std::array surfaces{borrowed(domain.positions), borrowed(outline != nullptr ? outline->mask : nullptr)};
    const std::array labels{borrowed(domain.charts), borrowed(domain.slots)};
    const auto absent = [](const auto& images) static { return std::ranges::all_of(images, [](id<MTLTexture> _Nullable image) static { return image == nil; }); };
    const auto readable = [&](const auto& images, MTLDataType kind) {
        return std::ranges::all_of(images, [&](id<MTLTexture> _Nullable image) { return image == nil || library.accepts(image, MTLTextureUsageShaderRead, kind); });
    };
    const auto whole = [&](id<MTLTexture> _Nullable image) { return image == nil || (image.width == domain.width && image.height == domain.height); };
    const auto& origin = domain.placement.origin;
    const auto& turn = domain.placement.turn;
    const std::array coordinates{origin.x, origin.y, origin.z, turn.x, turn.y, turn.z, turn.w, domain.overlap, domain.feather, domain.stretch, passes.finest};
    const auto search = passes.exposure != nullptr ? *passes.exposure : Relief_sky_view{};
    const bool relief =
        passes.exposure != nullptr || passes.finest > 0.0F || passes.weathering != nullptr || passes.wash != nullptr || passes.grouping != nullptr || (outline != nullptr && outline->mask != nullptr);
    const auto most = library.longest_side();
    const bool pictured = relief || !absent(surfaces) || !absent(labels);
    return graphics::scheduling::valid(
        {{.holds = domain.width > 0U && domain.height > 0U && std::max(domain.width, domain.height) <= (pictured ? most : std::uint32_t{1U << std::numeric_limits<float>::digits}),
             .reason = "the domain is empty or longer than this device can address"},
            {.holds = std::isfinite(domain.placement.texel) && (domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief && domain.placement.texel >= 0.0F)),
                .reason = "the domain states no finite meters per texel"},
            {.holds = std::ranges::all_of(coordinates, [](float value) static { return std::isfinite(value); }) && domain.overlap >= 0.0F && domain.feather >= 0.0F && passes.finest >= 0.0F,
                .reason = "the placement and relief scales must be finite, with nonnegative distances"},
            {.holds = domain.stretch >= 0.0F && domain.stretch <= 1.0F, .reason = "a spacing stretches by a share from 0 to 1"},
            {.holds =
                    !(domain.overlap > 0.0F) || domain.positions != nullptr
                    || ((domain.across != metal_wrap_mode_code_periodic || domain.width >= Seams::least_side) && (domain.down != metal_wrap_mode_code_periodic || domain.height >= Seams::least_side)),
                .reason = "a tile closed by a cut needs 10 texels or more along each side that repeats"},
            {.holds = domain.across <= metal_wrap_mode_code_mirror && domain.down <= metal_wrap_mode_code_mirror, .reason = "the domain uses an unknown wrapping mode"},
            {.holds = search.slices <= relief_slices && search.steps <= relief_steps && search.steps != 1U, .reason = "sky exposure takes up to 64 slices and 2 to 256 steps, 0 for the usual count"},
            {.holds = domain.padding <= 32767U, .reason = "padding reaches at most 32,767 texels"},
            {.holds = outline == nullptr || (outline->mask == nullptr) != (outline->drawing == nullptr), .reason = "an outline needs a mask or a drawing, and not both"},
            {.holds = outline == nullptr || outline->channel < sizeof(simd_float4) / sizeof(float), .reason = "a mask has four channels"},
            {.holds = outline == nullptr || outline->drawing == nullptr || outline->drawing->paths->path_count > 0U, .reason = "a drawing needs the path of one unit or more"},
            {.holds = outline == nullptr || outline->mask == nullptr
                      || std::max(domain.width, domain.height) <= (domain.across == metal_wrap_mode_code_periodic || domain.down == metal_wrap_mode_code_periodic ? 16384U : 32767U),
                .reason = "a mask takes 16,384 texels a side where it repeats and 32,767 elsewhere"},
            {.holds = (passes.wash == nullptr || library.catalog->lanes(passes.wash->property) > passes.wash->lane)
                      && (passes.grouping == nullptr || library.catalog->lanes(passes.grouping->property) > passes.grouping->lane),
                .reason = "wash and grouping read a lane their property does not have"},
            {.holds = std::ranges::all_of(surfaces, whole) && std::ranges::all_of(labels, whole), .reason = "positions, charts, slots and the mask of an outline have the size of the domain"},
            {.holds = readable(inputs, MTLDataTypeFloat) && readable(surfaces, MTLDataTypeFloat) && readable(labels, MTLDataTypeUInt),
                .reason = "the input maps must be readable on this device, with unsigned charts and slots"},
            {.holds = supplies.size() <= std::size_t{material_supplies_most} / material_plane_lanes
                      && std::ranges::all_of(supplies, std::bind_front(graphics::materials::states_supply, std::cref(library))),
                .reason = "up to 32 supplies each give a texture readable on this device, a finite radius and lanes of properties a surface holds. Normals and regions are taken whole and as stored, "
                          "regions from an unsigned texture"}});
}

// --- [LIFETIME]

material_bake::material_bake(std::shared_ptr<const Program> stated, const Domain& over, Environment around, double bytes, scheduling_pace paced, bool crosses)
    : domain{over},
      environment{std::move(around)},
      recorder{.domain = domain, .queue = stated->library->queue, .storing = {.memory = stated->library->queue->memory()}},
      pace_{paced},
      budget_{bytes},
      supplied_{
          std::views::concat(environment.maps(),
              std::array{borrowed(over.bounds.positions), borrowed(over.bounds.charts), borrowed(over.bounds.slots), borrowed(environment.outline ? environment.outline->mask : nullptr)})
          | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
          | std::ranges::to<std::vector<id<MTLTexture>>>()
      },
      steps_{recorder, paced, {.settle = [this] { stages.settle(); }, .stop = [this] { stop(); }, .forget = [this] { forget(); }}},
      crosses_{crosses} {
    environment.hold(recorder.storing);
    stages.open(std::move(stated));
    surveys.plan(*stages.program, stages.evaluations, stages.formings());
    plan_overview();
}

auto material_bake::create(const material_program& program,
    std::optional<const material_instance&> instance,
    const material_domain& domain,
    std::optional<const material_environment&> environment,
    float memory,
    scheduling_pace pace) -> std::expected<std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>>, Failure> {
    const auto around = environment ? *environment : material_environment{};
    const auto made = [&](std::shared_ptr<const Program> stated) -> std::expected<std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>>, Failure> {
        const auto share = static_cast<double>(memory > 0.0F ? std::min(memory, 1.0F) : usual_memory);
        const auto bytes = share * static_cast<double>(stated->library->room());
        std::unique_ptr<material_bake, std::constant_wrapper<material_bake_destroy>> bake{
            new material_bake{std::move(stated), Domain{.bounds = domain, .owner = owner_of(instance)}, Environment{around}, bytes, pace}
        };
        bake->fit(1U);
        const auto outcome = bake->recorder.storing.outcome;
        return outcome.transform([&] { return std::move(bake); });
    };
    return validate_program(*program.state, domain)
        .and_then([&] { return validate_domain(*program.state->library, domain, around); })
        .and_then([&] { return instanced(program.state, instance); })
        .and_then(made);
}

auto material_bake::inputs() const -> const std::vector<id<MTLTexture>>& { return supplied_; }

auto material_bake::forget() -> void {
    steps_.clear();
    request_ = {};
    surveys.forget();
    stages.forget();
    seams.found = false;
    delivery.forget();
    recorder.storing.outcome = {};
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), &material_bake::forget);
}

// --- [OVERVIEW]

auto material_bake::plan_overview() -> void {
    surveys.storms = nullptr;
    const auto& bounds = domain.bounds;
    const bool drawn = environment.outline && environment.outlines == nil;
    const bool coarsens = domain.covers_all() && bounds.charts == nullptr && !drawn;
    const auto storm = crosses_ ? surveys.pitch() : 0.0F;
    const bool weathers = coarsens && storm >= 2.0F * bounds.placement.texel;
    const auto pitch = weathers ? storm : seams.pitch();
    const auto over = coarsens && std::isfinite(pitch) ? domain.at_pitch(pitch) : domain;
    const bool coarser = over.all().texels() < domain.all().texels() && std::min(over.extent.x, over.extent.y) >= Seams::least_side;
    auto taken = overview_ != nullptr && overview_->domain.extent == over.extent && overview_->crosses_ == weathers ? std::move(overview_) : nullptr;
    std::ranges::for_each(data::outcomes::borrowed(coarser ? taken.get() : nullptr), [this](material_bake& held) { held.adopt(stages.program, domain.owner); });
    overview_ = !coarser ? nullptr : taken != nullptr ? std::move(taken) : std::make_unique<material_bake>(stages.program, over, environment, budget_, pace_, weathers);
    surveys.storms = overview_ != nullptr && weathers ? &overview_->surveys : nullptr;
}

auto material_bake::follow(const std::array<graphics::materials::Tile_seam, 2U>& cuts) -> void {
    seams.cuts = cuts;
    seams.found = true;
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), [&](material_bake& held) { held.follow(cuts); });
}

auto material_bake::looked() const -> bool { return seams.found && surveys.measured && unsurveyed().empty(); }

auto material_bake::rest() -> void {
    stages.rest();
    delivery.forget();
}

auto material_bake::look(Progress progress) -> std::expected<bool, Failure> {
    const auto queued = [&] -> std::expected<void, Failure> {
        steps_.restart(preparing_steps());
        return recorder.storing.outcome;
    };
    const auto begun = steps_.empty() ? fitted(1U).and_then([&] { return contain(queued); }) : std::expected<void, Failure>{};
    return begun.and_then([&] { return advance(progress); }).transform([&] { return steps_.empty(); });
}

auto material_bake::overview_step(bool returns) -> Forming_task {
    auto& held = *overview_;
    const auto cut = held.seams.pitch() < INFINITY && !held.seams.found ? held.seams.extents() : std::array<metal_grid_origin, 2U>{};
    const auto crossing = held.unsurveyed() | std::views::transform([&](std::size_t index) { return held.work_over(held.domain.all(), held.surveys.held[index].source); });
    const auto closing = cut | std::views::transform([&](metal_grid_origin strip) { return 2.0 * held.work_over({.size = {.x = strip.x, .y = strip.y}}, held.count()); });
    const auto stands = [this, &held] { held.environment.raised = stages.placement.value_or(graphics::materials::Placement_maps{}).relief; };
    const auto recorded = [=, this, &held] {
        stands();
        held.recorder.send = recorder.send;
        recorder.storing.outcome = recorder.storing.outcome.and_then([&] {
            held.steps_.restart(held.preparing_steps(false));
            return held.steps_.gather().transform([](bool) static {});
        });
    };
    Forming_task step{.work = std::ranges::fold_left(closing, std::ranges::fold_left(crossing, 0.0, std::plus{}), std::plus{}), .lasts = true};
    step.run = returns ? std::function<void()>{} : recorded;
    const auto looking = [=, &held](Progress progress) {
        stands();
        return held.look(progress).transform([&](bool whole) {
            std::ranges::for_each(whole ? std::optional{&held} : std::nullopt, &material_bake::rest);
            return whole;
        });
    };
    step.alone = returns ? std::function<std::expected<bool, Failure>(Progress)>{looking} : nullptr;
    return step;
}

// --- [WORK]

auto material_bake::work_over(const Window& window, std::size_t surface) const -> double { return window.texels() * static_cast<double>(stages.formings()[surface].steps.size()); }

auto material_bake::surveys_over(const Window& window, std::size_t surface) const -> double {
    return std::ranges::fold_left(surveys.needs_of(window, surface), work_over(window, surface), [&](double held, const auto& entry) {
        const auto& survey = surveys.held[entry.first];
        const auto over = surveys.window_over(survey, entry.second);
        return held + (surveys.covers(survey, entry.second) ? 0.0 : work_over(over, survey.source) + over.texels());
    });
}

auto material_bake::part_steps(const Window& window, std::size_t surface, bool lasts, const std::function<void(const Window&)>& work) -> std::vector<Forming_task> {
    return parts_of(window, plan_.part) | std::views::transform([&](const Window& part) {
        return Forming_task{
            .run =
                [=, this] {
                    auto made = measuring_steps(part, surface);
                    made.append_range(parts_of(part, largest_piece) | std::views::transform([&](const Window& piece) {
                        return Forming_task{.run = std::bind_front(work, piece), .work = work_over(piece, surface), .lasts = lasts};
                    }));
                    steps_.add(std::move(made));
                },
            .work = surveys_over(part, surface),
            .expands = true
        };
    }) | std::ranges::to<std::vector>();
}

auto material_bake::survey_steps(std::size_t index, const Window& need) -> std::vector<Forming_task> {
    const auto& survey = surveys.held[index];
    const auto over = surveys.window_over(survey, need);
    const auto source = survey.source;
    std::vector<Forming_task> made{};
    made.push_back({.run = [=, this] { surveys.begin(index, over); }, .lasts = true});
    made.append_range(part_steps(over, source, true, [=, this](const Window& part) {
        const auto measured = [this](const material_plane& stated) {
            Plane plane{*stages.program->library, stated};
            plane.lanes.missing = !domain.covers_all() && stated.lanes[0].property == material_property_coat_height ? 1U : 0U;
            return plane;
        };
        delivery.form({.planes = surveys.planes_of(index) | std::views::transform(measured) | std::ranges::to<std::vector>(), .base = over.first}, part, source);
    }));
    made.push_back({.run = [=, this] { surveys.finish(index, over, need); }, .settled = [=, this] { surveys.release(index); }, .work = over.texels(), .lasts = true});
    return made;
}

auto material_bake::measuring_steps(const Window& window, std::size_t surface) -> std::vector<Forming_task> {
    const auto needs = surveys.needs_of(window, surface);
    return needs
           | std::views::filter([&](const auto& entry) { return !surveys.covers(surveys.held[entry.first], entry.second); })
           | std::views::transform([&](const auto& entry) { return survey_steps(entry.first, entry.second); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto material_bake::unsurveyed() const -> std::vector<std::size_t> {
    return std::views::indices(crosses_ ? surveys.held.size() : 0UZ) | std::views::filter([this](std::size_t index) {
        const auto& survey = surveys.held[index];
        return surveys.whole(survey) && !surveys.covers(survey, domain.all());
    }) | std::ranges::to<std::vector>();
}

auto material_bake::preparing_steps(bool returns) -> std::vector<Forming_task> {
    std::vector<Forming_task> made{};
    const auto added = [&](bool due, Forming_task step) { made.insert(made.end(), due ? 1U : 0U, std::move(step)); };
    added(!stages.evaluations.prepared(), stages.evaluations.preparing(steps_));
    added(!stages.placement, {.run = [this] { stages.placement = graphics::materials::place(recorder, environment); }, .work = domain.all().texels(), .lasts = true});
    const bool sampled = returns && stages.samples();
    added(sampled, {.run = [this] { stages.sample(); }});
    added(sampled, {.run = [this] { stages.learn(); }, .waits = true});
    const bool looks = overview_ != nullptr && !overview_->looked();
    added(looks, looks ? overview_step(returns) : Forming_task{});
    const auto cuts = seams.found || overview_ != nullptr ? std::array<metal_grid_origin, 2U>{} : seams.extents();
    std::ranges::for_each(std::views::indices(std::uint32_t{cuts.size()}), [&](std::uint32_t axis) {
        const auto cut = cuts[axis];
        const Window strip{.size = {.x = cut.x, .y = cut.y}};
        added(cut.x > 0U, {.run = [=, this] { seams.find(axis, cut); }, .work = 2.0 * work_over(strip, count()), .lasts = true});
    });
    const auto mark = [this](bool found) {
        return [=, this] {
            seams.cuts = overview_ != nullptr ? overview_->seams.cuts : seams.cuts;
            seams.found = surveys.measured = found;
        };
    };
    added(!seams.found || !surveys.measured, {.run = mark(true), .undone = mark(false), .lasts = true});
    std::ranges::for_each(unsurveyed(), [&](std::size_t index) { made.append_range(survey_steps(index, domain.all())); });
    return made;
}

// --- [ADVANCING]

auto material_bake::stop() -> void {
    stages.revert();
    recorder.storing.outcome = {};
}

auto material_bake::advance(Progress progress) -> std::expected<void, Failure> { return steps_.advance(*stages.program, work_over({.size = largest_piece}, count()), progress); }

// --- [MEMORY]

auto material_bake::fit(std::uint32_t reduction, double beside) -> void {
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), [](material_bake& held) static { held.fit(1U); });
    const auto overview = overview_ != nullptr ? overview_->cost() : material_cost{};
    const auto rests = beside + (overview_ != nullptr && overview_->crosses_ ? overview_->plan_.kept : 0.0);
    const auto fitted = graphics::materials::side_for(stages, budget_, reduction);
    std::ranges::for_each(fitted != stages.side ? std::optional{fitted} : std::nullopt, [this](std::uint32_t across) {
        stages.resize(across);
        delivery.forget();
    });
    plan_ = graphics::materials::plan_memory(stages, budget_ - rests);
    const auto cost = graphics::materials::cost_of(stages, plan_, largest_piece, pace_.share > 0.0F ? pace_.share : scheduling_pace_shared.share);
    const std::unique_lock held{guard_};
    cost_ = {
        .bytes = std::max(static_cast<std::uint64_t>(plan_.peak + rests), overview.bytes),
        .least = std::max(static_cast<std::uint64_t>(plan_.least + rests), overview.least),
        .allowed = static_cast<std::uint64_t>(budget_),
        .seconds = cost.seconds + overview.seconds,
        .parts = cost.parts + overview.parts
    };
}

auto material_bake::fitted(std::uint32_t reduction, double beside) -> std::expected<void, Failure> {
    fit(reduction, beside);
    const auto megabytes = [](std::uint64_t bytes) static { return static_cast<double>(bytes) / 0x1p20; };
    return stages.side < reduction       ? failure(Cause::out_of_memory, "one source block exceeds the memory this bake may hold")
           : cost_.bytes > cost_.allowed ? failure(Cause::out_of_memory, std::format("the domain needs {:.0f} MB and the bake may hold {:.0f} MB", megabytes(cost_.least), megabytes(cost_.allowed)))
                                         : std::expected<void, Failure>{};
}

auto material_bake::cost() const -> material_cost {
    const std::unique_lock held{guard_};
    return cost_;
}

// --- [WINDOWS]

auto material_bake::begin_writing(const material_window& window, bool returns) -> std::expected<void, Failure> {
    auto wanted = Output::over(*stages.program->library, window);
    const auto queued = [&] -> std::expected<void, Failure> {
        stages.keep(wanted.window, wanted.reduction, room());
        const auto padded = delivery.padded(wanted);
        auto made = preparing_steps(returns);
        made.append_range(part_steps(wanted.window, count(), false, [this, formed = padded ? padded->formed : wanted](const Window& piece) {
            stages.keeping = true;
            delivery.form(formed, piece, count());
            stages.keeping = false;
        }));
        std::ranges::for_each(padded, [&](const graphics::materials::Padded_output& held) {
            auto bare = held.formed;
            bare.rows = nil;
            std::ranges::for_each(
                held.borders, [&](const Window& border) { made.append_range(part_steps(border, count(), false, [this, bare](const Window& piece) { delivery.form(bare, piece, count()); })); });
            made.push_back({.run = [this, wanted, held] { delivery.pad(wanted, held); }, .work = held.formed.window.texels()});
        });
        made.push_back(
            {.run = [] static {},
                .settled =
                    [this] {
                        stages.finish_keeping();
                        request_ = {};
                    }});
        steps_.restart(std::move(made));
        request_ = wanted;
        return recorder.storing.outcome;
    };
    const auto started = [&] {
        surveys.ask(domain.relief.texel_size.x > 0.0F ? wanted.measures() : graphics::materials::Wanted_measures{});
        return fitted(wanted.reduction, delivery.padding_bytes(wanted)).and_then([&] { return contain(queued); });
    };
    const auto* const held = std::get_if<Output>(&request_);
    return held != nullptr && *held == wanted && !steps_.empty() ? std::expected<void, Failure>{} : validate_window(*this, window, wanted).and_then(started);
}

auto material_bake::write(const material_window& window, Progress progress) -> std::expected<void, Failure> {
    return begin_writing(window).and_then([&] { return advance(progress); });
}

auto material_bake::measure(std::uint64_t rows, Progress progress) -> std::expected<std::optional<material_measure>, Failure> {
    const Range_request wanted{.rows = rows != 0U ? rows : ~std::uint64_t{0U} >> (std::numeric_limits<std::uint64_t>::digits - material_texel_rows)};
    const auto queued = [&] -> std::expected<void, Failure> {
        stages.keep_before(count());
        stages.keep(domain.all(), 1U, room());
        const id<MTLBuffer> range = recorder.storing.copy(std::array{graphics::materials::unmeasured()});
        auto made = preparing_steps();
        made.append_range(part_steps(domain.all(), count(), false, [this, range](const Window& piece) {
            stages.keeping = true;
            delivery.measure(piece, range);
            stages.keeping = false;
        }));
        steps_.restart(std::move(made));
        range_ = range;
        request_ = wanted;
        return recorder.storing.outcome;
    };
    const auto started = [&] {
        surveys.ask(domain.relief.texel_size.x > 0.0F ? Output{.row_mask = wanted.rows}.measures() : graphics::materials::Wanted_measures{});
        return fitted(1U).and_then([&] { return contain(queued); });
    };
    const auto* const held = std::get_if<Range_request>(&request_);
    const auto begun = held != nullptr && *held == wanted && !steps_.empty() ? std::expected<void, Failure>{} : started();
    return begun.and_then([&] { return advance(progress); }).transform([&] -> std::optional<material_measure> {
        const auto found = [&] {
            auto measure = graphics::materials::measured(*static_cast<const Texel_range*>(range_.contents));
            measure.varying &= wanted.rows;
            request_ = {};
            return measure;
        };
        return steps_.empty() ? std::optional{found()} : std::nullopt;
    });
}

auto material_bake::survey(const Window& window, Progress progress) -> std::expected<void, Failure> {
    const auto queued = [&] -> std::expected<void, Failure> {
        auto made = preparing_steps();
        made.push_back({.run = [this, window] { steps_.add(measuring_steps(window, count())); }, .work = surveys_over(window, count()) - work_over(window, count()), .expands = true});
        steps_.restart(std::move(made));
        request_ = window;
        return recorder.storing.outcome;
    };
    const auto* const held = std::get_if<Window>(&request_);
    const auto begun = held != nullptr && *held == window && !steps_.empty() ? std::expected<void, Failure>{} : fitted(1U).and_then([&] { return contain(queued); });
    return begun.and_then([&] { return advance(progress); });
}

// --- [COMPARING]

auto material_bake::comparing_steps(material_bake& other, const std::function<void(const Window&)>& compared) -> std::vector<Forming_task> {
    const Texels part{.x = std::min(plan_.part.x, other.plan_.part.x), .y = std::min(plan_.part.y, other.plan_.part.y)};
    const auto measures_over = [](const material_bake& bake, const Window& window) static { return bake.surveys_over(window, bake.count()) - bake.work_over(window, bake.count()); };
    auto made = preparing_steps();
    made.push_back({.run = [this, &other] {
        other.stages.placement = stages.placement;
        other.follow(seams.cuts);
    }});
    std::ranges::for_each(parts_of(domain.all(), part), [&](const Window& window) {
        made.push_back({.alone = [&other, window](Progress held) { return other.survey(window, held).transform([&] { return other.steps_.empty(); }); }, .work = measures_over(other, window)});
        made.push_back({.run = [this, window] { steps_.add(measuring_steps(window, count())); }, .work = measures_over(*this, window), .expands = true});
        made.append_range(parts_of(window, largest_piece) | std::views::transform([&](const Window& piece) {
            return Forming_task{.run = std::bind_front(compared, piece), .work = work_over(piece, count()) + other.work_over(piece, other.count())};
        }));
    });
    return made;
}

auto material_bake::compare(const material_program& program, std::optional<const material_instance&> instance, const material_threshold& least, id<MTLTexture> _Nullable difference, Progress progress)
    -> std::expected<material_difference, Failure> {
    const auto& bounds = domain.bounds;
    const auto beside = 0.5 * budget_;
    const auto limit = material_threshold_resolved(least);
    const auto compared = [&](std::shared_ptr<const Program> stated) -> std::expected<material_difference, Failure> {
        auto over = domain;
        over.owner = owner_of(instance);
        material_bake other{std::move(stated), over, environment, beside, pace_};
        const id<MTLBuffer> found = recorder.storing.copy(std::array{material_difference_none});
        const auto unchanged = other.domain.owner == domain.owner ? unchanged_stages(*stages.program, *other.stages.program) : 0U;
        const auto formed = [&](const Tile& tile) {
            other.stages.follow(stages, unchanged);
            return other.seams.form(tile, other.count());
        };
        const auto form = [&](const Window& piece) {
            other.recorder.send = recorder.send;
            stages.keeping = other.stages.keeping = true;
            std::ranges::for_each(tiles_in(piece, domain.extent, std::min(stages.side, other.stages.side)), [&](const Tile& tile) {
                auto pass = Recorder::pass({.name = "material_compared"},
                    tile,
                    {difference, borrowed(bounds.positions), borrowed(bounds.slots)},
                    {{0U, found}, {3U, seams.form(tile, count())}, {4U, formed(tile)}},
                    domain.region(tile, stages.side));
                pass.arguments.append_range(
                    std::array<Argument, 2U>{{{.slot = 1U, .value = graphics::scheduling::bytes(limit)}, {.slot = 5U, .value = graphics::scheduling::bytes(other.stages.side)}}});
                recorder.enqueue(pass);
            });
            stages.keeping = other.stages.keeping = false;
            recorder.storing.outcome = recorder.storing.outcome.and_then([&] { return other.recorder.storing.outcome; });
        };
        const auto queued = [&] -> std::expected<void, Failure> {
            stages.keep_before(unchanged);
            stages.keep(domain.all(), 1U, room());
            steps_.restart(comparing_steps(other, form));
            return recorder.storing.outcome;
        };
        request_ = {};
        const auto outcome = contain([&] { return other.fitted(1U).and_then([&] { return fitted(1U, beside); }).and_then(queued).and_then([&] { return advance(progress); }); });
        stages.keeping = false;
        steps_.clear();
        return outcome.transform([&] { return *static_cast<const material_difference*>(found.contents); });
    };
    const auto compatible = [&] {
        const auto& own = *stages.program;
        return graphics::scheduling::valid(
            {{.holds = own.library == program.state->library, .reason = "both programs of a comparison come from one library"},
                {.holds = own.library->accepts(difference, MTLTextureUsageShaderWrite) && difference.width == bounds.width && difference.height == bounds.height,
                    .reason = "a comparison needs a writable floating point texture of the size of the domain"},
                {.holds = independent(std::array<id<MTLTexture> _Nullable, 1U>{difference}, inputs(), own.images, program.state->images),
                    .reason = "the texture of a comparison overlaps a material input"}});
    };
    return compatible().and_then([&] { return validate_program(*program.state, bounds); }).and_then([&] { return instanced(program.state, instance); }).and_then(compared);
}

// --- [EDITING]

auto material_bake::adopt(std::shared_ptr<const Program> stated, Host_object owner) -> void {
    const auto prior = stages.program;
    const bool same = std::exchange(domain.owner, owner) == owner && prior->library == stated->library;
    const auto unchanged = unchanged_stages(*prior, *stated);
    steps_.clear();
    request_ = {};
    same ? stop() : forget();
    auto measured = std::exchange(surveys.held, {});
    surveys.forming.clear();
    recorder.queue = stated->library->queue;
    stages.open(std::move(stated));
    surveys.plan(*stages.program, stages.evaluations, stages.formings());
    const bool closes_alike = same && seams.stays(*prior, unchanged);
    surveys.inherit(std::move(measured), closes_alike ? unchanged : 0U);
    surveys.measured = false;
    stages.keep_before(unchanged);
    seams.found = seams.found && closes_alike;
    plan_overview();
}

auto material_bake::edit(const material_program& program, std::optional<const material_instance&> instance) -> std::expected<void, Failure> {
    const auto taken = [&](std::shared_ptr<const Program> stated) -> std::expected<void, Failure> {
        adopt(std::move(stated), owner_of(instance));
        fit(1U);
        return recorder.storing.outcome;
    };
    const auto compatible = [&](std::shared_ptr<const Program> stated) { return validate_program(*stated, domain.bounds).transform([&] { return std::move(stated); }); };
    return instanced(program.state, instance).and_then(compatible).and_then(taken);
}

// --- [INTERFACE]

auto material_program_domain_read(const material_program* program, float width, uint32_t columns, uint32_t rows) noexcept -> material_domain {
    constexpr auto overlap_share = 0.125F;
    constexpr auto feather_share = 0.25F;
    const auto texel = (width > 0.0F ? width : program->state->width()) / static_cast<float>(std::max(columns, 1U));
    const auto overlap = overlap_share * texel * static_cast<float>(std::min(columns, rows));
    return {
        .placement = {.texel = texel},
        .width = columns,
        .height = rows,
        .across = metal_wrap_mode_code_periodic,
        .down = metal_wrap_mode_code_periodic,
        .overlap = overlap,
        .feather = feather_share * overlap,
        .stretch = 1.0F
    };
}

auto material_program_radii_read(const material_program* program, float* _Nullable radii, size_t capacity) noexcept -> size_t {
    const auto found = graphics::materials::convexity_radii(*program->state);
    std::ranges::copy(found | std::views::take(capacity), data::outcomes::borrowed(radii, capacity).begin());
    return found.size();
}

auto material_bake_create(material_program* program,
    const material_instance* _Nullable instance,
    const material_domain* domain,
    const material_environment* _Nullable environment,
    float memory,
    scheduling_pace pace,
    material_bake* _Nullable* _Nonnull bake,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return material_bake::create(*program, data::outcomes::borrowed(instance), *domain, data::outcomes::borrowed(environment), memory, pace).transform([&](auto made) { *bake = made.release(); });
    }));
}

auto material_bake_cost_read(const material_bake* bake) noexcept -> material_cost { return bake->cost(); }

auto material_bake_edit(material_bake* bake, material_program* program, const material_instance* _Nullable instance, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] { return bake->edit(*program, data::outcomes::borrowed(instance)); }));
}

auto material_bake_measure(material_bake* bake,
    uint64_t row_mask,
    uint32_t parts,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    material_measure* measure,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return bake->measure(row_mask, {.parts = parts, .cancelled = cancelled, .share = share}).transform([&](const std::optional<material_measure>& found) {
            std::ranges::for_each(found, [&](const material_measure& held) { *measure = held; });
        });
    }));
}

auto material_bake_write(material_bake* bake,
    const material_window* window,
    void* _Nullable commands,
    uint32_t parts,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto buffer = (__bridge id<MTLCommandBuffer>)commands;
        const auto whole = [&] { std::ranges::for_each(data::outcomes::borrowed(share), [](double& into) static { into = 1.0; }); };
        return buffer != nil ? bake->record(*window, buffer).transform(whole) : bake->write(*window, {.parts = parts, .cancelled = cancelled, .share = share});
    }));
}

auto material_bake_compare(material_bake* bake,
    material_program* other,
    const material_instance* _Nullable instance,
    const material_threshold* _Nullable least,
    void* difference,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    material_difference* found,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return bake->compare(*other, data::outcomes::borrowed(instance), least != nullptr ? *least : material_threshold{}, borrowed(difference), {.cancelled = cancelled, .share = share})
            .transform([&](const material_difference& held) { *found = held; });
    }));
}

auto material_bake_destroy(material_bake* _Nullable bake) noexcept -> void { std::default_delete<material_bake>{}(bake); }
