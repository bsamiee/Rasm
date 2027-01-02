#include "bake.hxx"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <format>
#include <functional>
#include <limits>
#include <ranges>
#include <span>
#include <tuple>
#include <utility>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/fields/reading.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"

#include "design.hxx"
#include "records.hxx"

using data::outcomes::each;
using graphics::scheduling::Argument;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_memory = 0.25F;
constexpr auto surface_share = 0.25;
constexpr Window largest_batch{.size = {.x = 2048, .y = 2048}};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANNING]

auto centered(const Domain& domain, Texels size) -> Window { return {.first = (domain.extent - size) / 2, .size = size}; }

auto priced(Formation& formation, const Memory_plan& plan) -> material_cost {
    const auto& [surveys, domain] = std::tie(formation.surveys, formation.domain);
    const auto parts = static_cast<double>(parts_of(domain.all(), plan.part).size());
    const auto seconds_over = [&](std::size_t surface, const Window& window) {
        return formation.stages.program->library->queue->demand(formation.stages.passes_over(window, surface))
            .transform([](const scheduling::Demand& needed) static { return needed.unmeasured > 0U ? std::numeric_limits<double>::quiet_NaN() : needed.seconds; })
            .value_or(std::numeric_limits<double>::quiet_NaN());
    };
    const auto whole = std::pair{seconds_over(formation.count(), domain.all()), domain.all().texels()};
    const auto formed = std::views::filter([&](const Relief_survey& survey) { return surveys.forms(survey); });
    const auto [seconds, texels] = std::ranges::fold_left(surveys.held | formed, whole, [&](std::pair<double, double> held, const Relief_survey& survey) {
        const bool entire = surveys.whole(survey);
        const auto over = entire ? domain.all() : surveys.window_over(survey, centered(domain, plan.part));
        const auto times = entire ? 1.0 : parts;
        return std::pair{held.first + times * seconds_over(survey.source, over), held.second + times * over.texels()};
    });
    return {.seconds = seconds / formation.recorder.share(), .parts = static_cast<std::uint32_t>(std::max(parts, std::ceil(texels / largest_batch.texels())))};
}

auto unchanged_stages(const Program& earlier, const Program& later) -> std::size_t {
    const auto& [before, after] = std::tie(earlier.surfaces, later.surfaces);
    const auto follows = [](const Node& node) static { return !node.made.controls.empty() || holds_guide(node.stage()); };
    const auto common = std::ranges::mismatch(before.nodes, after.nodes).in1;
    const auto end = before.fields == after.fields ? common : std::ranges::find_if(before.nodes.begin(), common, follows);
    const auto equal = static_cast<std::size_t>(end - before.nodes.begin());
    return before.graph.seed != after.graph.seed ? 0UZ : before.graph.formed == after.graph.formed ? equal : std::min({equal, before.graph.formed, after.graph.formed});
}

}

// --- [INSTANCES]

auto owner_of(std::optional<const material_instance&> instance) -> Host_object {
    return instance ? Host_object{.object = instance->object, .instance = instance->instance, .face = instance->face} : Host_object{};
}

auto Instanced::repeats(const Program& earlier) const -> bool {
    const auto& held = earlier.surfaces;
    const auto same = [&](const Built& graph) { return graph.seed == held.graph.seed && graph.formed == held.graph.formed && graph.nodes == held.nodes && graph.fields == held.fields; };
    return composed ? same(*composed) : images == earlier.images;
}

auto Instanced::made() && -> std::expected<std::shared_ptr<const Program>, Failure> {
    const auto read = [&](Built graph, std::span<const Stage_parts> parts) { return Program::make(*program->library, std::move(graph), program->backing, parts); };
    return composed                    ? read(*std::move(composed), {})
           : images == program->images ? std::expected<std::shared_ptr<const Program>, Failure>{program}
                                       : read(textured(Built::of(program->surfaces), stated), program->parts);
}

namespace {

auto substituted(std::optional<const material_instance&> instance) {
    const auto stated = instance.value_or(material_instance{});
    return data::outcomes::borrowed(stated.textures, stated.texture_count) | std::views::transform([](const auto& image) static { return id<MTLTexture>{image}; });
}

auto displaced(const Program& original, const Program& effective, std::optional<const material_instance&> instance) -> std::vector<id<MTLTexture>> {
    const auto tail = substituted(instance) | std::views::drop(effective.images.size()) | std::views::transform(scheduling::filled<id<MTLTexture>>);
    return original.images == effective.images ? std::vector<id<MTLTexture>>{} : std::views::concat(original.images, tail | std::views::join) | std::ranges::to<std::vector>();
}

}

auto instanced(const std::shared_ptr<const Program>& program, std::optional<const material_instance&> instance) -> std::expected<Instanced, Failure> {
    const auto textures = substituted(instance);
    const auto stated = instance.value_or(material_instance{});
    const auto given = data::outcomes::borrowed(stated.given, stated.given_count);
    const auto& surfaces = program->surfaces;
    const auto chosen = [](const auto& pair) static {
        const auto& [held, other] = pair;
        return scheduling::filled(other).value_or(held);
    };
    const auto resolved = [&](std::optional<Built> graph) {
        return Instanced{
            .program = program,
            .stated = stated,
            .images = textures.empty() ? program->images : std::views::zip(program->images, textures) | std::views::transform(chosen) | std::ranges::to<std::vector>(),
            .composed = std::move(graph)
        };
    };
    const auto compose = [&] { return composed(*program->library->catalog, surfaces, given).transform([&](Built graph) { return std::optional{textured(std::move(graph), stated)}; }); };
    return textures.size() != stated.texture_count || (stated.texture_count != 0U && textures.size() != surfaces.images.size())
               ? failure(Cause::invalid, std::format("the instance gives {} textures for {} images", stated.texture_count, surfaces.images.size()))
           : given.size() != stated.given_count ? failure(Cause::invalid, "the instance counts records it does not hold")
                                                : (given.empty() ? std::expected<std::optional<Built>, Failure>{std::nullopt} : compose()).transform(resolved);
}

auto holds_guide(const Definition& definition) -> bool {
    return holds(definition, [](const material_parameter& parameter) static { return parameter.kind == material_parameter_kind_guide; });
}

// --- [VALIDATION]

auto validate_program(const Program& program, const material_domain& domain) -> std::expected<void, Failure> {
    const auto& library = *program.library;
    const bool measures = program.measures<material_weathering, material_shelter, material_curvature, material_edge>();
    return scheduling::valid(
        {{.holds = library.layouts.surface > 0U, .reason = "the shader libraries lack the buffer layout of a required bake kernel"},
            {.holds = !measures || (domain.placement.texel > 0.0F && std::max(domain.width, domain.height) <= longest_side(library)),
                .reason = "a stage measures the relief around a point, so the domain states its meters per texel and fits the textures of this device"}});
}

auto validate_domain(const Library& library, const material_domain& domain, const material_environment& environment, bool sampled) -> std::expected<void, Failure> {
    const auto& passes = environment.passes;
    const auto* const outline = passes.outline;
    const auto supplies = data::outcomes::borrowed(environment.supplies, environment.supply_count);
    const std::array surfaces{id<MTLTexture>{domain.positions}, outline != nullptr ? id<MTLTexture>{outline->mask} : nil};
    const std::array labels{id<MTLTexture>{domain.charts}, id<MTLTexture>{domain.slots}};
    const auto absent = [](const auto& images) static { return std::ranges::all_of(images, [](id<MTLTexture> _Nullable image) static { return image == nil; }); };
    const auto readable = [&](const auto& images, MTLDataType kind) {
        return std::ranges::all_of(images, [&](id<MTLTexture> _Nullable image) { return image == nil || accepts(library, image, MTLTextureUsageShaderRead, kind); });
    };
    const auto whole = [&](id<MTLTexture> _Nullable image) { return image == nil || (image.width == domain.width && image.height == domain.height); };
    const auto& origin = domain.placement.origin;
    const auto& turn = domain.placement.turn;
    const std::array coordinates{origin.x, origin.y, origin.z, turn.x, turn.y, turn.z, turn.w, domain.overlap, domain.feather, domain.stretch, passes.finest, passes.reach};
    const auto search = passes.exposure != nullptr ? *passes.exposure : imaging_relief_sky_view{};
    const bool relief =
        passes.exposure != nullptr || passes.finest > 0.0F || passes.weathering != nullptr || passes.wash != nullptr || passes.grouping != nullptr || (outline != nullptr && outline->mask != nullptr);
    const auto most = longest_side(library);
    const bool pictured = relief || !absent(surfaces) || !absent(labels);
    return scheduling::valid(
        {{.holds = domain.width > 0U && domain.height > 0U && std::max(domain.width, domain.height) <= (pictured ? most : (1U << std::uint32_t{std::numeric_limits<float>::digits})),
             .reason = "the domain is empty or longer than this device can address"},
            {.holds = std::isfinite(domain.placement.texel) && (domain.placement.texel > 0.0F || ((sampled || domain.positions != nullptr) && !relief && domain.placement.texel >= 0.0F)),
                .reason = "the domain states no finite meters per texel"},
            {.holds = std::ranges::all_of(coordinates, [](float value) static { return std::isfinite(value); }) && domain.overlap >= 0.0F && domain.feather >= 0.0F && passes.finest >= 0.0F
                      && passes.reach >= 0.0F,
                .reason = "the placement and relief scales must be finite, with nonnegative distances"},
            {.holds = domain.stretch >= 0.0F && domain.stretch <= 1.0F, .reason = "a spacing stretches by a share from 0 to 1"},
            {.holds =
                    !(domain.overlap > 0.0F) || domain.positions != nullptr
                    || ((domain.across != shading_texture_wrap_periodic || domain.width >= Seams::least_side) && (domain.down != shading_texture_wrap_periodic || domain.height >= Seams::least_side)),
                .reason = "a tile closed by a cut needs 10 texels or more along each side that repeats"},
            {.holds = domain.across <= shading_texture_wrap_mirror && domain.down <= shading_texture_wrap_mirror, .reason = "the domain uses an unknown wrapping mode"},
            {.holds = search.slices <= imaging_relief_slices && search.steps <= imaging_relief_steps && search.steps != 1U,
                .reason = "sky exposure takes up to 64 slices and 2 to 256 steps, 0 for the usual count"},
            {.holds = domain.padding <= 32767U, .reason = "padding reaches at most 32,767 texels"},
            {.holds = outline == nullptr || (outline->mask == nullptr) != (outline->drawing == nullptr), .reason = "an outline needs a mask or a drawing, and not both"},
            {.holds = outline == nullptr || outline->channel < sizeof(simd_float4) / sizeof(float), .reason = "a mask has four channels"},
            {.holds = outline == nullptr || outline->drawing == nullptr || outline->drawing->paths->path_count > 0U, .reason = "a drawing needs the path of one unit or more"},
            {.holds = outline == nullptr || outline->mask == nullptr
                      || std::max(domain.width, domain.height) <= (domain.across == shading_texture_wrap_periodic || domain.down == shading_texture_wrap_periodic ? 16384U : 32767U),
                .reason = "a mask takes 16,384 texels a side where it repeats and 32,767 elsewhere"},
            {.holds = (passes.wash == nullptr || library.catalog->lanes(passes.wash->property) > passes.wash->lane)
                      && (passes.grouping == nullptr || library.catalog->lanes(passes.grouping->property) > passes.grouping->lane),
                .reason = "wash and grouping read a lane their property does not have"},
            {.holds = std::ranges::all_of(surfaces, whole) && std::ranges::all_of(labels, whole), .reason = "positions, charts, slots and the mask of an outline have the size of the domain"},
            {.holds = readable(surfaces, MTLDataTypeFloat) && readable(labels, MTLDataTypeUInt), .reason = "the input maps must be readable on this device, with unsigned charts and slots"},
            {.holds = supplies.size() == environment.supply_count, .reason = "the environment counts supplies it does not hold"},
            {.holds = supplies.size() <= std::size_t{material_supplies_most} / material_plane_lanes, .reason = "a surface takes up to 32 supplies"}})
        .and_then([&] { return each(std::views::enumerate(supplies), [&](const auto& entry) { return states_supply(library, static_cast<std::size_t>(std::get<0>(entry)), std::get<1>(entry)); }); });
}

namespace {

auto validate_window(const Bake& bake, const Output& output) -> std::expected<void, Failure> {
    const auto& program = *bake.stages.program;
    const auto& library = *program.library;
    const auto target = output.size();
    const auto fits = [&](int axis) { return std::max(std::int64_t{output.reduction}, output.window.size[axis]) <= bake.domain.extent[axis] - output.window.first[axis]; };
    return scheduling::valid(
        {{.holds = fits(0) && fits(1) && (output.rows != nil || !output.planes.empty()), .reason = "the output window and its source blocks must fit inside the domain"},
            {.holds = output.writable(library, target), .reason = "every plane needs a writable texture on this device at the common output size"},
            {.holds = accepts_rows(library, output.rows, output.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(output.textures(), bake.inputs(), program.images), .reason = "the bake destinations overlap one another or a material input"}});
}

}

// --- [FORMATION]

Formation::Formation(Recorder& into, std::shared_ptr<const Program> stated, Domain over, Environment around)
    : recorder{into}, domain{std::move(over)}, environment{std::move(around)} {
    domain.hold(recorder.storing());
    environment.hold(recorder.storing());
    open(std::move(stated));
}

auto Formation::open(std::shared_ptr<const Program> stated, std::size_t unchanged) -> void {
    stages.open(std::move(stated), unchanged);
    surveys.plan(*stages.program, stages.evaluations, stages.plans);
}

auto Formation::inputs() const -> std::vector<id<MTLTexture>> {
    const auto& bounds = domain.bounds;
    return std::views::concat(environment.maps(),
               std::array{id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.charts}, id<MTLTexture>{bounds.slots}, environment.outline ? id<MTLTexture>{environment.outline->mask} : nil})
           | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
           | std::ranges::to<std::vector<id<MTLTexture>>>();
}

auto Formation::laying_tasks() -> std::vector<Task> {
    const id<MTLTexture> _Nullable normals = environment.normals();
    const auto texels = (environment.outline ? domain.all().texels() : 0.0) + static_cast<double>(normals.width * normals.height);
    std::vector<Task> made(stages.evaluations.prepared() ? 0U : 1U, Task{.run = [this] { stages.evaluations.prepare(); }, .undone = [this] { stages.evaluations.forget(); }});
    made.insert(
        made.end(), stages.placement ? 0U : 1U, Task{.run = [this] { stages.placement = place(recorder, domain, environment); }, .undone = [this] { stages.placement.reset(); }, .work = texels});
    return made;
}

auto Formation::run(Progress progress, std::shared_ptr<const Program> other) const -> std::expected<void, Failure> {
    const std::array<std::shared_ptr<const void>, 2U> retained{stages.program, std::move(other)};
    return recorder.advance(work_over(largest_batch.texels(), count()), std::span{retained}.first(retained.back() != nullptr ? 2UZ : 1UZ), progress);
}

auto Formation::change(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> Unchanged {
    const auto prior = stages.program;
    const auto risen = [this] {
        return std::tuple{environment.supplied(material_property_height), environment.supplied(material_property_geometry_normal), environment.cycles, environment.outline.has_value()};
    };
    const auto before = risen();
    const bool same = std::exchange(domain.owner, owner) == owner && prior->library == stated->library;
    const auto unchanged = same ? unchanged_stages(*prior, *stated) : 0UZ;
    same ? stages.revert() : stages.forget();
    recorder.follow(stated->library->queue);
    std::ranges::for_each(around, [this](const Environment& next) {
        environment = next;
        environment.hold(recorder.storing());
    });
    const bool restarts = around && (before != risen() || environment.outline);
    stages.placement = restarts ? std::nullopt : std::move(stages.placement);
    Unchanged kept{.earlier = std::exchange(surveys.held, {})};
    open(std::move(stated), around ? 0U : unchanged);
    kept.closes = same && !restarts && seams.stays(*prior, unchanged);
    kept.surveys.assign_range(surveys.held | std::views::transform([&](const Relief_survey& survey) {
        const auto known = std::ranges::find_if(kept.earlier, [&](const Relief_survey& held) { return held.answers(survey); });
        const bool stands = known != kept.earlier.end() && kept.closes && survey.source <= unchanged && !(around && stages.sheltered(survey.source));
        return stands ? std::optional{static_cast<std::size_t>(known - kept.earlier.begin())} : std::nullopt;
    }));
    return kept;
}

// --- [LIFETIME]

Bake::Bake(Recorder& into, std::shared_ptr<const Program> stated, Domain over, Environment around, double bytes, bool crosses)
    : Formation{into, std::move(stated), std::move(over), std::move(around)}, budget_{bytes}, crosses_{crosses} {
    plan_overview(false);
}

auto Bake::make(std::shared_ptr<const Program> stated, Domain over, Environment around, float memory, scheduling_pace pace, std::vector<id<MTLTexture>> replaced)
    -> std::expected<std::unique_ptr<material_bake>, Failure> {
    const auto share = static_cast<double>(memory > 0.0F ? std::min(memory, 1.0F) : usual_memory);
    const auto bytes = share * static_cast<double>(stated->library->room());
    auto bake = std::make_unique<material_bake>(std::move(stated), std::move(over), std::move(around), bytes, pace);
    bake->work.displaced_ = std::move(replaced);
    return bake->work.refitted().transform([&] { return std::move(bake); });
}

auto Bake::create(const material_program& program,
    std::optional<const material_instance&> instance,
    const material_domain& over,
    std::optional<const material_environment&> outside,
    float memory,
    scheduling_pace pace) -> std::expected<std::unique_ptr<material_bake>, Failure> {
    const auto around = outside.value_or(material_environment{});
    const auto opened = [&](std::shared_ptr<const Program> stated) {
        auto replaced = displaced(*program.state, *stated, instance);
        return make(std::move(stated), Domain{.bounds = over, .owner = owner_of(instance)}, Environment{around}, memory, pace, std::move(replaced));
    };
    return scheduling::valid({{.holds = std::isfinite(memory) && memory >= 0.0F, .reason = "requires a finite nonnegative share", .control = "memory"}})
        .and_then([&] { return validate_program(*program.state, over); })
        .and_then([&] { return validate_domain(*program.state->library, over, around); })
        .and_then([&] { return instanced(program.state, instance); })
        .and_then(&Instanced::made)
        .and_then(opened);
}

auto Bake::abandon(bool discard) -> void {
    recorder.restart();
    request_.reset();
    data::outcomes::walk(this, [discard](Bake* held) {
        const auto release = [&] {
            held->surveys.forget();
            held->stages.forget();
            held->seams.cuts = {};
            held->seams.found = false;
            held->delivery.forget();
            held->environment.raised = nil;
        };
        discard ? release() : held->surveys.forming.clear();
        return held->overview_ ? std::optional{held->overview_.get()} : std::nullopt;
    });
}

auto Bake::undone(const Failure& cause) -> std::expected<void, Failure> {
    cause.cause == Cause::cancelled ? stages.revert() : abandon(true);
    recorder.storing().outcome = {};
    return std::unexpected{cause};
}

auto Bake::rest() -> void {
    stages.scratch = {};
    delivery.forget();
}

// --- [OVERVIEW]

auto Bake::plan_overview(bool surrounded) -> void {
    surveys.storms = nullptr;
    const auto& bounds = domain.bounds;
    const bool drawn = environment.outline && environment.outlines == nil;
    const bool coarsens = domain.covers_all() && bounds.charts == nullptr && !drawn;
    const auto storm = crosses_ ? surveys.pitch() : 0.0F;
    const bool weathers = coarsens && storm >= 2.0F * bounds.placement.texel;
    const auto pitch = weathers ? storm : seams.pitch();
    auto over = coarsens && std::isfinite(pitch) ? domain.at_pitch(pitch) : domain;
    const bool coarser = over.all().texels() < domain.all().texels() && std::cmp_greater_equal(std::min(over.extent.x, over.extent.y), Seams::least_side);
    auto taken = coarser && overview_ != nullptr && overview_->domain.extent == over.extent && overview_->crosses_ == weathers ? std::move(overview_) : nullptr;
    auto around = environment;
    around.borrows = true;
    std::ranges::for_each(data::outcomes::borrowed(taken.get()), [&](Bake& held) { held.adopt(stages.program, domain.owner, surrounded ? std::optional{around} : std::optional<Environment>{}); });
    overview_ = !coarser ? nullptr : taken != nullptr ? std::move(taken) : std::make_unique<Bake>(recorder, stages.program, std::move(over), std::move(around), budget_, weathers);
    surveys.storms = overview_ != nullptr && weathers ? &overview_->surveys : nullptr;
}

auto Bake::close(const std::array<Tile_seam, 2U>& cuts) -> void {
    seams.cuts = cuts;
    seams.found = true;
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), [&](Bake& held) { held.close(cuts); });
}

// --- [TASKS]

auto Bake::measuring_work(const Window& window, std::optional<std::size_t> reader) const -> double {
    return std::ranges::fold_left(surveys.needs_of(window, reader), 0.0, [this](double held, const auto& entry) {
        const auto& survey = surveys.held[entry.first];
        const auto texels = surveys.window_over(survey, entry.second).texels();
        return held + (surveys.covers(survey, entry.second) ? 0.0 : (surveys.forms(survey) ? work_over(texels, survey.source) : 0.0) + texels);
    });
}

auto Bake::measuring_tasks(const Window& window, std::optional<std::size_t> reader) -> std::vector<Task> {
    return surveys.needs_of(window, reader)
           | std::views::filter([this](const auto& entry) { return !surveys.covers(surveys.held[entry.first], entry.second); })
           | std::views::transform([this](const auto& entry) { return survey_tasks(entry.first, entry.second); })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto Bake::window_tasks(const Window& window, std::shared_ptr<const Output> output, std::optional<std::size_t> survey) -> std::vector<Task> {
    const auto surface = surveys.surface_of(survey);
    const auto source = survey || window != output->window ? std::optional{surface} : std::nullopt;
    const auto tile_task = [this, surface, output, source](const Tile& tile) {
        const auto form = [this, output, source, tile] { std::ranges::for_each(scheduling::filled(seams.form(tile, source)), [&](id<MTLBuffer> state) { delivery.write(*output, state, tile); }); };
        return Task{.run = form, .settled = [this] { stages.settle(); }, .work = work_over(static_cast<double>(tile.width) * tile.height, surface)};
    };
    const auto part_task = [&](const Window& part) {
        const auto expand = [this, survey, reduction = output->reduction, part, tile_task] {
            auto made = measuring_tasks(part, survey);
            made.append_range(tiles_in(part, domain.extent, std::int64_t{stages.side / reduction} * reduction) | std::views::transform(tile_task));
            recorder.add(std::move(made));
        };
        return Task{.run = expand, .work = measuring_work(part, survey) + work_over(part.texels(), surface), .expands = true};
    };
    return parts_of(window, plan_.part) | std::views::transform(part_task) | std::ranges::to<std::vector>();
}

auto Bake::survey_tasks(std::size_t index, const Window& need) -> std::vector<Task> {
    const auto over = surveys.window_over(surveys.held[index], need);
    const auto output = std::make_shared<Output>(Output{.base = over.first});
    const auto prepare = [this, index, over, output] {
        output->planes.clear();
        surveys.begin(index, over);
        std::ranges::for_each(data::outcomes::find(surveys.forming, index), [&](const Relief_forming& forming) {
            std::ranges::for_each(forming.planes, [&](const auto& entry) {
                const auto& [map, formed] = entry;
                auto& plane = output->planes.emplace_back(*stages.program->library, formed.texture, formed.lanes);
                plane.lanes.missing = map == Formed_map::relief && !domain.covers_all() ? 1U : 0U;
            });
        });
    };
    const auto undone = [this, index] { surveys.held[index].forget(); };
    std::vector<Task> made{{.run = prepare, .undone = undone}};
    made.append_range(surveys.forms(surveys.held[index]) ? window_tasks(over, output, index) : std::vector<Task>{});
    made.push_back({.run = [this, index, over, need] { surveys.finish(index, over, need); }, .settled = [this, index] { surveys.forming.erase(index); }, .undone = undone, .work = over.texels()});
    return made;
}

auto Bake::preparing_tasks() -> std::vector<Task> {
    auto made = laying_tasks();
    made.insert(made.end(), stages.samples() ? 1U : 0U, Task{.run = [this] { stages.sample(); }});
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), [&](Bake& held) {
        auto looks = held.preparing_tasks();
        const auto due = looks.empty() ? 0U : 1U;
        const auto released = [this, &held] {
            recorder.wait();
            held.rest();
        };
        const auto lent = [this, &held] {
            rest();
            held.environment.raised = stages.placement.value_or(Placement_maps{}).relief;
        };
        made.insert(made.end(), due, Task{.run = lent});
        made.append_range(std::move(looks));
        made.insert(made.end(), due, Task{.run = released});
    });
    const auto closing = [&] {
        const auto cuts = overview_ == nullptr ? seams.extents() : std::array<shading_kernel_origin, 2U>{};
        std::vector<Task> closes{};
        std::ranges::for_each(std::views::indices(std::uint32_t{cuts.size()}) | std::views::filter([&](std::uint32_t axis) { return cuts[axis].x > 0U; }), [&](std::uint32_t axis) {
            const auto cut = cuts[axis];
            closes.push_back({.run = [this, axis, cut] { seams.find(axis, cut); }, .work = 2.0 * work_over(static_cast<double>(cut.x) * cut.y, count())});
        });
        closes.push_back(
            {.run = [this] { close(data::outcomes::borrowed(overview_.get()).transform([](const Bake& held) static { return held.seams.cuts; }).value_or(seams.cuts)); },
                .undone = [this] { seams.found = false; }});
        return closes;
    };
    made.append_range(seams.found ? std::vector<Task>{} : closing());
    const auto missing = [this](std::size_t index) { return surveys.whole(surveys.held[index]) && !surveys.covers(surveys.held[index], domain.all()); };
    std::ranges::for_each(std::views::indices(crosses_ ? surveys.held.size() : 0UZ) | std::views::filter(missing), [&](std::size_t index) { made.append_range(survey_tasks(index, domain.all())); });
    return made;
}

auto Bake::advance(Progress progress, std::shared_ptr<const Program> other) -> std::expected<void, Failure> {
    const auto finished = [this] {
        stages.finish_keeping();
        return std::optional<Output>{};
    };
    const auto ran = [&] { request_ = recorder.finished() ? finished() : std::exchange(request_, std::nullopt); };
    return contain([&] { return run(progress, std::move(other)).transform(ran); }).or_else(std::bind_front(&Bake::undone, this));
}

// --- [MEMORY]

auto Bake::laid_bytes() const -> Held_bytes { return placement_bytes(domain, environment).beside(stages.evaluations.held_bytes()); }

auto Bake::planned(double budget, std::uint32_t reduction) const -> Memory_plan {
    constexpr auto smallest_part = std::int64_t{256};
    const auto measured = [&](Texels size) {
        return std::ranges::fold_left(surveys.needs_of(centered(domain, size)), Held_bytes{}, [&](Held_bytes held, const auto& entry) {
            const auto& survey = surveys.held[entry.first];
            return surveys.whole(survey) || !crosses_ ? held : held.beside(surveys.bytes_over(survey, surveys.window_over(survey, entry.second)));
        });
    };
    const auto standing = laid_bytes().beside(overview_ == nullptr ? seams.held_bytes() : Held_bytes{});
    const auto entire = std::ranges::fold_left(
        surveys.held, standing, [&](Held_bytes held, const Relief_survey& survey) { return surveys.whole(survey) && crosses_ ? held.beside(surveys.bytes_over(survey, domain.all())) : held; });
    const auto texels = static_cast<double>(stages.tile_texels());
    const auto working = texels * static_cast<double>(stages.tile_bytes() + sizeof(material_texel));
    const auto kept = entire.kept + texels * static_cast<double>(stages.evaluations.texel_bytes());
    const std::int64_t block = reduction;
    const auto half = [=](std::int64_t length) { return (length + 2 * block - 1) / (2 * block) * block; };
    const auto fitting = [&](this const auto& next, Texels size) -> Memory_plan {
        const auto held = entire.beside(measured(size));
        const auto peak = working + held.kept + held.working;
        const auto halved = size.x >= size.y ? Texels{.x = half(size.x), .y = size.y} : Texels{.x = size.x, .y = half(size.y)};
        const auto smaller = size.longest() > std::max(smallest_part, block) ? next(halved) : Memory_plan{.least = peak};
        return peak <= budget || peak <= smaller.least ? Memory_plan{.part = size, .peak = peak, .least = std::min(peak, smaller.least), .kept = kept} : smaller;
    };
    return fitting(domain.extent);
}

auto Bake::fit(std::uint32_t reduction, double beside) -> void {
    delivery.fit(surface_share * budget_, reduction);
    const auto standing = laid_bytes().kept + static_cast<double>(stages.tile_texels()) * static_cast<double>(stages.evaluations.texel_bytes());
    std::ranges::for_each(data::outcomes::borrowed(overview_.get()), [&](Bake& held) { held.fit(1U, beside + standing); });
    const auto overview = overview_ != nullptr ? overview_->cost() : material_cost{};
    const auto rests = beside + (overview_ != nullptr ? overview_->plan_.kept : 0.0);
    plan_ = planned(budget_ - rests, reduction);
    const auto price = recorder.storing().outcome ? priced(*this, plan_) : material_cost{};
    const std::unique_lock held{guard_};
    cost_ = {
        .bytes = std::max(static_cast<std::uint64_t>(plan_.peak + rests), overview.bytes),
        .least = std::max(static_cast<std::uint64_t>(plan_.least + rests), overview.least),
        .allowed = static_cast<std::uint64_t>(budget_),
        .seconds = price.seconds + overview.seconds,
        .parts = price.parts + overview.parts
    };
}

auto Bake::fitted(std::uint32_t reduction, double beside) -> std::expected<void, Failure> {
    fit(reduction, beside);
    const auto megabytes = [](std::uint64_t bytes) static { return static_cast<double>(bytes) / 0x1p20; };
    return stages.side < reduction       ? failure(Cause::out_of_memory, "one source block exceeds the memory this bake may hold")
           : cost_.bytes > cost_.allowed ? failure(Cause::out_of_memory, std::format("the domain needs {:.0f} MB and the bake may hold {:.0f} MB", megabytes(cost_.least), megabytes(cost_.allowed)))
                                         : std::expected<void, Failure>{};
}

auto Bake::refitted() -> std::expected<void, Failure> {
    return contain([this] {
        fit(1U, 0.0);
        return recorder.storing().outcome;
    });
}

auto Bake::cost() const -> material_cost {
    const std::unique_lock held{guard_};
    return cost_;
}

// --- [WINDOWS]

auto Bake::keep(const Window& window, std::uint32_t reduction, Texels part, std::uint32_t side) -> void {
    auto tiles = parts_of(window, part)
                 | std::views::transform([&](const Window& block) { return tiles_in(block, domain.extent, std::int64_t{side / reduction} * reduction); })
                 | std::views::join
                 | std::views::transform([this](const Tile& tile) { return Cut_place::part(tile, seams.copies(tile)); });
    stages.keep({.source = window, .reduction = reduction, .tiles = {std::from_range, tiles}}, budget_ - static_cast<double>(cost_.bytes));
}

auto Bake::begin(const Output& wanted) -> std::expected<void, Failure> {
    const auto queued = [&] -> std::expected<void, Failure> {
        const auto padded = delivery.padded(wanted);
        keep(wanted.window, wanted.reduction, plan_.part, stages.side);
        delivery.begin(wanted);
        auto made = preparing_tasks();
        made.append_range(window_tasks(wanted.window, std::make_shared<const Output>(padded ? padded->formed : wanted)));
        std::ranges::for_each(padded, [&](const Padded_output& held) {
            auto bare = std::make_shared<Output>(held.formed);
            bare->rows = nil;
            std::ranges::for_each(held.borders, [&](const Window& border) { made.append_range(window_tasks(border, bare)); });
            made.push_back({.run = [this, wanted, held] { delivery.pad(wanted, held); }, .work = held.formed.window.texels()});
        });
        recorder.restart(std::move(made));
        request_ = wanted;
        return recorder.storing().outcome;
    };
    abandon();
    request(domain.relief.texel_size.x > 0.0F ? wanted.measures() : Wanted_measures{});
    return contain([&] { return fitted(wanted.reduction, delivery.padding_bytes(wanted)).and_then(queued); }).or_else(std::bind_front(&Bake::undone, this));
}

auto Bake::write(const material_window& window, Progress progress, std::optional<scheduling_commands> commands) -> std::expected<void, Failure> {
    const auto start = [&](const Output& wanted) {
        return !commands && !recorder.finished() && request_ == wanted ? std::expected<void, Failure>{} : validate_window(*this, wanted).and_then([&] { return begin(wanted); });
    };
    const auto whole = [&] { std::ranges::for_each(data::outcomes::borrowed(progress.share), [](double& into) static { std::atomic_ref{into}.store(1.0, std::memory_order_relaxed); }); };
    return Output::over(*stages.program->library, window).and_then(start).and_then([&] { return commands ? record(*commands).transform(whole) : advance(progress); });
}

auto Bake::measure(std::uint64_t rows, Progress progress) -> std::expected<std::optional<material_measure>, Failure> {
    const Output wanted{
        .row_mask = rows != 0U ? rows : ~std::uint64_t{0U} >> (std::uint32_t{std::numeric_limits<std::uint64_t>::digits} - material_texel_rows), .window = domain.all(), .ranged = true
    };
    const auto measured = [&] {
        auto found = delivery.measured();
        found.varying &= wanted.row_mask;
        return found;
    };
    return (!recorder.finished() && request_ == wanted ? std::expected<void, Failure>{} : begin(wanted)).and_then([&] { return advance(progress); }).transform([&] {
        return request_ ? std::nullopt : std::optional{measured()};
    });
}

auto Bake::record(scheduling_commands commands) -> std::expected<void, Failure> {
    const auto outcome = contain([&] { return recorder.record(commands, stages.program); });
    recorder.storing().outcome = {};
    const auto restore = [this] {
        rest();
        stages.revert();
        stages.evaluations.resize(stages.side);
        return recorder.storing().outcome.has_value();
    };
    const bool kept = !outcome.value_or(true) && restore();
    abandon(!kept);
    recorder.storing().outcome = {};
    return outcome.transform([](bool) static {});
}

// --- [COMPARING]

auto Bake::compare(const material_program& program, std::optional<const material_instance&> instance, const material_threshold& least, id<MTLTexture> _Nullable difference, Progress progress)
    -> std::expected<material_difference, Failure> {
    const auto& bounds = domain.bounds;
    const auto beside = 0.5 * budget_;
    auto limit = least;
    std::ranges::for_each(std::array{&material_threshold::color, &material_threshold::gloss, &material_threshold::slope, &material_threshold::share, &material_threshold::gain},
        [&](auto member) { limit.*member = limit.*member > 0.0F ? limit.*member : material_threshold_seen.*member; });
    const auto compared = [&](std::shared_ptr<const Program> stated, id<MTLBuffer> found, const material_difference& measured) -> std::expected<material_difference, Failure> {
        auto over = domain;
        over.owner = owner_of(instance);
        Bake other{recorder, std::move(stated), over, environment, beside};
        const auto unchanged = other.domain.owner == domain.owner ? unchanged_stages(*stages.program, *other.stages.program) : 0U;
        const auto compare_tile = [&](const Tile& tile) {
            const id<MTLBuffer> _Nullable own = seams.form(tile);
            const id<MTLBuffer> _Nullable moved = other.seams.form(tile);
            auto pass = Recorder::pass({.name = "material_compared"},
                tile,
                {difference, id<MTLTexture>{bounds.positions}, id<MTLTexture>{bounds.slots}},
                {{0U, found}, {3U, own}, {4U, moved}},
                domain.region(tile, stages.side));
            pass.arguments.append_range(std::array<Argument, 2U>{{{.slot = 1U, .value = scheduling::bytes(limit)}, {.slot = 5U, .value = scheduling::bytes(other.stages.side)}}});
            recorder.enqueue(std::move(pass));
        };
        const auto work = [&](const Window& window) { return work_over(window.texels(), count()) + other.work_over(window.texels(), other.count()); };
        const auto part_task = [&](const Window& window) {
            const auto expand = [&, window] {
                auto made = other.measuring_tasks(window);
                made.append_range(measuring_tasks(window));
                made.append_range(tiles_in(window, domain.extent, std::min(stages.side, other.stages.side)) | std::views::transform([&](const Tile& tile) {
                    return Task{.run = std::bind_front(compare_tile, tile), .settled = [this] { stages.settle(); }, .work = work({.size = {.x = tile.width, .y = tile.height}})};
                }));
                recorder.add(std::move(made));
            };
            return Task{.run = expand, .work = other.measuring_work(window) + measuring_work(window) + work(window), .expands = true};
        };
        const auto beginning = [&] {
            other.stages.placement = stages.placement;
            other.close(seams.cuts);
            auto made = other.preparing_tasks();
            made.push_back({.run = [&] { other.stages.follow(stages, unchanged); }});
            recorder.add(std::move(made));
        };
        const auto queued = [&] -> std::expected<void, Failure> {
            const Texels part{.x = std::min(plan_.part.x, other.plan_.part.x), .y = std::min(plan_.part.y, other.plan_.part.y)};
            stages.keep_before(unchanged);
            keep(domain.all(), 1U, part, std::min(stages.side, other.stages.side));
            auto made = preparing_tasks();
            made.push_back({.run = beginning, .expands = true});
            made.append_range(parts_of(domain.all(), part) | std::views::transform(part_task));
            recorder.restart(std::move(made));
            return recorder.storing().outcome;
        };
        abandon();
        const auto outcome = contain([&] { return other.fitted().and_then([&] { return fitted(1U, beside); }).and_then(queued); }).or_else(std::bind_front(&Bake::undone, this)).and_then([&] {
            return advance(progress, other.stages.program);
        });
        abandon();
        recorder.storing().outcome = {};
        const auto restored = refitted();
        recorder.storing().outcome = {};
        return outcome.and_then([&] { return restored; }).transform([&] { return measured; });
    };
    const auto clear = [&](const auto&... held) {
        return scheduling::Rule{.holds = independent(std::array<id<MTLTexture> _Nullable, 1U>{difference}, held...), .reason = "the texture of a comparison overlaps a material input"};
    };
    const auto compatible = [&] {
        const auto& own = *stages.program;
        return scheduling::valid(
            {{.holds = own.library == program.state->library, .reason = "both programs of a comparison come from one library"},
                {.holds = accepts(*own.library, difference, MTLTextureUsageShaderWrite) && difference.width == bounds.width && difference.height == bounds.height,
                    .reason = "a comparison needs a writable floating point texture of the size of the domain"},
                clear(inputs(), own.images, displaced_, program.state->images)});
    };
    const auto apart = [&](std::shared_ptr<const Program> stated) { return scheduling::valid({clear(stated->images, substituted(instance))}).transform([&] { return std::move(stated); }); };
    return compatible()
        .and_then([&] { return validate_program(*program.state, bounds); })
        .and_then([&] { return instanced(program.state, instance); })
        .and_then(&Instanced::made)
        .and_then(apart)
        .and_then([&](std::shared_ptr<const Program> stated) {
            constexpr std::array alike{material_difference{.low = {.x = ~0U, .y = ~0U}}};
            return scheduling::buffer(recorder.storing().memory, std::as_bytes(std::span{alike})).and_then([&](id<MTLBuffer> found) {
                return data::outcomes::present(static_cast<const material_difference*>(found.contents), Failure{.cause = Cause::failed, .message = "the result of a comparison cannot be read"})
                    .and_then([&](const material_difference& measured) { return compared(std::move(stated), found, measured); });
            });
        });
}

// --- [EDITING]

auto Bake::adopt(std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around) -> void {
    surveys.storms = nullptr;
    auto kept = change(std::move(stated), owner, around);
    const auto retained = [&](const auto& pair) { return !around || !surveys.crosses(std::get<0>(pair)); };
    std::ranges::for_each(std::views::zip(surveys.held, kept.surveys) | std::views::filter(retained), [&](auto pair) {
        auto& [survey, known] = pair;
        std::ranges::for_each(known, [&](std::size_t index) { survey = std::move(kept.earlier[index]); });
    });
    seams.found = seams.found && kept.closes;
    plan_overview(around.has_value());
}

auto Bake::take(std::shared_ptr<const Program> stated, Host_object owner, const std::optional<Environment>& around, std::vector<id<MTLTexture>> replaced) -> std::expected<void, Failure> {
    recorder.storing().outcome = {};
    const auto outcome = contain([&] {
        abandon(domain.owner != owner || stages.program->library != stated->library);
        adopt(stated, owner, around);
        return recorder.storing().outcome;
    });
    auto previous = std::move(displaced_);
    displaced_ = stages.program == stated ? std::move(replaced) : std::move(previous);
    return outcome.and_then([this] { return refitted(); });
}

auto Bake::edit(const material_program& program, std::optional<const material_instance&> instance, std::optional<const material_environment&> around) -> std::expected<void, Failure> {
    const auto taken = [&](const std::shared_ptr<const Program>& stated) {
        return take(stated, owner_of(instance), around.transform([](const material_environment& next) static { return Environment{next}; }), displaced(*program.state, *stated, instance));
    };
    const auto compatible = [&](std::shared_ptr<const Program> stated) {
        const auto surrounded = [&] { return around ? validate_domain(*stated->library, domain.bounds, *around) : std::expected<void, Failure>{}; };
        return validate_program(*stated, domain.bounds).and_then(surrounded).transform([&] { return std::move(stated); });
    };
    return instanced(program.state, instance).and_then(&Instanced::made).and_then(compatible).and_then(taken);
}

// --- [INTERFACE]

extern "C" auto material_program_domain_read(const material_program* program, float width, uint32_t columns, uint32_t rows) noexcept -> material_domain {
    constexpr auto overlap_share = 0.125F;
    constexpr auto feather_share = 0.25F;
    const auto texel = (width > 0.0F ? width : program->state->width()) / static_cast<float>(std::max(columns, 1U));
    const auto overlap = overlap_share * texel * static_cast<float>(std::min(columns, rows));
    return {
        .placement = {.texel = texel},
        .width = columns,
        .height = rows,
        .across = shading_texture_wrap_periodic,
        .down = shading_texture_wrap_periodic,
        .overlap = overlap,
        .feather = feather_share * overlap,
        .stretch = 1.0F
    };
}

extern "C" auto material_program_radii_read(const material_program* program, float* _Nullable radii, size_t capacity) noexcept -> size_t {
    const auto found = convexity_radii(*program->state);
    std::ranges::copy(found | std::views::take(capacity), data::outcomes::borrowed(radii, capacity).begin());
    return found.size();
}

extern "C" auto material_bake_create(material_program* program,
    const material_instance* _Nullable instance,
    const material_domain* domain,
    const material_environment* _Nullable environment,
    float memory,
    scheduling_pace pace,
    material_bake* _Nullable* _Nonnull bake,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error,
        [&] { return Bake::create(*program, data::outcomes::borrowed(instance), *domain, data::outcomes::borrowed(environment), memory, pace).transform([&](auto made) { *bake = made.release(); }); });
}

extern "C" auto material_bake_cost_read(const material_bake* bake) noexcept -> material_cost { return bake->work.cost(); }

extern "C" auto material_bake_edit(
    material_bake* bake, material_program* program, const material_instance* _Nullable instance, const material_environment* _Nullable environment, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] { return bake->work.edit(*program, data::outcomes::borrowed(instance), data::outcomes::borrowed(environment)); });
}

extern "C" auto material_bake_measure(
    material_bake* bake, uint64_t row_mask, uint32_t parts, const uint32_t* _Nullable cancelled, double* _Nullable share, material_measure* measure, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] {
        return bake->work.measure(row_mask, {.parts = parts, .cancelled = cancelled, .share = share}).transform([&](const std::optional<material_measure>& found) {
            std::ranges::for_each(found, [&](const material_measure& held) { *measure = held; });
        });
    });
}

extern "C" auto material_bake_write(material_bake* bake,
    const material_window* window,
    METAL_OBJECT(MTLCommandBuffer) _Nullable commands,
    uint32_t parts,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] {
        const auto lent = graphics::scheduling::filled(commands).transform([](auto buffer) static { return scheduling_commands{.current = buffer}; });
        return bake->work.write(*window, {.parts = parts, .cancelled = cancelled, .share = share}, lent);
    });
}

extern "C" auto material_bake_compare(material_bake* bake,
    material_program* other,
    const material_instance* _Nullable instance,
    const material_threshold* _Nullable least,
    METAL_OBJECT(MTLTexture) difference,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    material_difference* found,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] {
        return bake->work.compare(*other, data::outcomes::borrowed(instance), least != nullptr ? *least : material_threshold{}, id<MTLTexture>{difference}, {.cancelled = cancelled, .share = share})
            .transform([&](const material_difference& held) { *found = held; });
    });
}

extern "C" auto material_bake_destroy(material_bake* _Nullable bake) noexcept -> void { std::default_delete<material_bake>{}(bake); }

}
