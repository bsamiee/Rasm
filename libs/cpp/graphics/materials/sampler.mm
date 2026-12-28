#include "sampler.hpp"

#import <Metal/MTLBuffer.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <utility>
#include <vector>

#include "baking/memory.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/transients.hpp"
#include "sampling/pages.hpp"
#include "sampling/relief.hpp"

#pragma clang assume_nonnull begin

using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::Domain;
using graphics::materials::Environment;
using graphics::materials::Exposure_maps;
using graphics::materials::Forming_queue;
using graphics::materials::Forming_task;
using graphics::materials::Host_object;
using graphics::materials::independent;
using graphics::materials::instanced;
using graphics::materials::Output;
using graphics::materials::owner_of;
using graphics::materials::Page;
using graphics::materials::Page_levels;
using graphics::materials::Page_map;
using graphics::materials::Page_tables;
using graphics::materials::Plane;
using graphics::materials::plane_kernel;
using graphics::materials::Program;
using graphics::materials::Progress;
using graphics::materials::Recorder;
using graphics::materials::Relief_pages;
using graphics::materials::Relief_survey;
using graphics::materials::Sampled_surface;
using graphics::materials::Stages;
using graphics::materials::Surveys;
using graphics::materials::Tile;
using graphics::materials::unchanged_stages;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Range;
using graphics::scheduling::Storing;
using graphics::scheduling::texture;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_memory = std::uint64_t{1U} << 28U;
constexpr auto tile_share = 0.375;
constexpr auto overview_share = 0.25;
constexpr auto closing_parts = 4U;
constexpr auto closing_runs = 1U << 2U;
constexpr auto largest_piece = 0x1p22;
constexpr auto tile_columns = 64U;
constexpr auto page_texels = std::uint32_t{material_page_slot} * material_page_slot;
constexpr std::array given_maps{
    &material_given::relief,
    &material_given::sky,
    &material_given::curvature,
    &material_given::ground,
    &material_given::runoff,
    &material_given::hardness,
    &material_given::supply,
    &material_given::mesh
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Points {
    std::array<id<MTLTexture> _Nullable, 3U> textures{};
    std::vector<Material_object> objects{};
    float spacing{};
    std::uint64_t contents{};

    auto extent() const -> MTLSize { return MTLSizeMake(textures.front().width, textures.front().height, 1U); }

    auto alike(const Points& other) const -> bool {
        return std::ranges::equal(std::as_bytes(std::span{objects}), std::as_bytes(std::span{other.objects})) && std::is_eq(spacing <=> other.spacing) && contents == other.contents;
    }

    auto operator==(const Points& other) const -> bool { return textures == other.textures && alike(other); }
};

struct Request {
    Points points{};
    Output output{};
    bool measures{};
    bool averages{};

    auto operator==(const Request&) const -> bool = default;
};

struct Run {
    std::uint32_t object{};
    std::uint32_t closing{};
    std::uint32_t first{};
    std::uint32_t count{};

    auto end() const -> std::uint32_t { return first + count; }
};

struct Batch {
    Run run;
    Tile tile;
};

struct Seen_points {
    Points stated{};
    MTLSize extent{};
    std::vector<Run> runs{};
    std::vector<Page> pages{};
    id<MTLBuffer> _Nullable targets{};
    bool whole{};
};

struct Overview_maps {
    float pitch{};
    std::vector<std::optional<Exposure_maps>> held{};
    std::array<graphics::materials::Tile_seam, 2U> cuts{};
};

struct Found_values {
    material_measure measure{};
    material_texel mean{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto points_of(const material_points& stated, Host_object owner) -> Points {
    auto objects = viewed(stated.objects, stated.object_count) | std::views::transform([](const material_sampled_object& row) static {
        return Material_object{.slot = row.slot, .object = row.object, .instance = row.instance, .face = row.face};
    }) | std::ranges::to<std::vector>();
    const bool named = !objects.empty() && stated.slots != nullptr;
    objects.resize(named ? objects.size() : 1U, Material_object{.slot = 0U, .object = owner.object, .instance = owner.instance, .face = owner.face});
    std::ranges::sort(objects, {}, &Material_object::slot);
    return {
        .textures = {borrowed(stated.places), borrowed(stated.steps), named ? borrowed(stated.slots) : nil},
        .objects = std::move(objects),
        .spacing = stated.spacing > 0.0F ? stated.spacing : 1.0F,
        .contents = stated.contents
    };
}

auto itself(std::size_t count) -> std::vector<std::optional<std::size_t>> {
    return std::views::indices(count) | std::views::transform([](std::size_t index) static { return std::optional{index}; }) | std::ranges::to<std::vector>();
}

auto pieces(std::size_t count, std::size_t each) -> std::size_t { return (count + each - 1U) / each; }

auto batches_of(std::span<const Run> runs, std::uint32_t side) -> std::vector<Batch> {
    return std::ranges::fold_left(runs, std::vector<Batch>{}, [&](std::vector<Batch> made, const Run& run) {
        const auto rows = run.closing != 0U ? side / closing_parts : side;
        const auto whole = side * rows;
        const auto place = [&](std::uint32_t offset, std::uint32_t width, std::uint32_t height) {
            const auto index = static_cast<std::uint32_t>(made.size());
            made.insert(made.end(),
                width * height > 0U ? 1U : 0U,
                {.run = {.object = run.object, .closing = run.closing, .first = run.first + offset, .count = width * height},
                    .tile = {.first = {.x = index % tile_columns * side, .y = index / tile_columns * side}, .width = width, .height = height}});
        };
        const auto rest = run.count % whole;
        std::ranges::for_each(std::views::indices(run.count / whole), [&](std::uint32_t index) { place(index * whole, side, rows); });
        place(run.count - rest, side, rest / side);
        place(run.count - rest % side, rest % side, 1U);
        return made;
    });
}

auto validate_sampling(const Program& program, const material_domain& domain, const material_environment& around) -> std::expected<void, Failure> {
    constexpr auto shown = 1024U;
    const auto& library = *program.library;
    auto over = domain;
    over.width = std::min(domain.width, shown);
    over.height = std::min(domain.height, shown);
    const auto closes = [](metal_wrap_mode_code wrap) static { return wrap == metal_wrap_mode_code_clamp || wrap == metal_wrap_mode_code_periodic; };
    const auto readable = [&](void* _Nullable map, MTLDataType kind) { return map == nullptr || library.accepts(borrowed(map), MTLTextureUsageShaderRead, kind); };
    return graphics::materials::validate_program(program, over).and_then([&] { return graphics::materials::validate_domain(library, over, {.passes = around.passes}); }).and_then([&] {
        return graphics::scheduling::valid(
            {{.holds = domain.positions == nullptr && domain.charts == nullptr && domain.slots == nullptr, .reason = "each call of a sampler states its points, so the domain is a plane"},
                {.holds = closes(domain.across) && closes(domain.down), .reason = "the domain of a sampler repeats or ends at its edges"},
                {.holds = Page_levels{domain}.closes(), .reason = "the domain of a sampler is longer than its relief can be prepared at this pitch"},
                {.holds = around.passes.outline == nullptr, .reason = "a sampler takes no outline"},
                {.holds = std::ranges::all_of(given_maps, [&](auto member) { return readable(around.given.*member, MTLDataTypeFloat); }) && readable(around.given.regions, MTLDataTypeUInt),
                    .reason = "the maps of the surroundings must be readable on this device, with unsigned regions"}});
    });
}

auto maps_of(const Environment& environment) -> std::vector<id<MTLTexture>> {
    return std::views::concat(environment.samples(), std::array{borrowed(environment.given.regions)})
           | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
           | std::ranges::to<std::vector<id<MTLTexture>>>();
}

}

// --- [TYPES] ---------------------------------------------------------------------------

struct material_sampler {
    material_sampler(const Sampled_surface& surface, double bytes, scheduling_pace paced)
        : domain_{.bounds = surface.domain, .owner = surface.owner},
          environment_{surface.environment},
          recorder_{.domain = domain_, .queue = surface.program->library->queue, .storing = {.memory = surface.program->library->queue->memory()}},
          relief_{recorder_, surface.domain},
          queue_{recorder_, paced, {.settle = [this] { stages_.settle(); }, .stop = [this] { stop(); }, .forget = [this] { forget(); }}},
          pace_{paced},
          budget_{bytes},
          supplied_{maps_of(environment_)} {
        stages_.parts = closing_parts;
        relief_.levels.table.closing = {seams_.strip(0U), seams_.strip(1U)};
        open(surface.program);
        relief_.plan(surveys_, {}, false);
        describe();
    }

    material_sampler(material_sampler&&) = delete;

    auto edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure>;

    auto write(const material_points& points, std::span<const material_plane> planes, const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure>;

    auto outcome() const -> std::expected<void, Failure> { return recorder_.storing.outcome; }

    auto domain() const -> const Domain& { return domain_; }

    auto library() const -> const graphics::materials::Library& { return *stages_.program->library; }

    auto stages_read() const -> std::span<const material_sampled_stage> { return shown_; }

private:
    auto count() const -> std::size_t { return stages_.program->surfaces.nodes.size(); }

    auto work_of(double points, std::size_t surface) const -> double { return points * static_cast<double>(stages_.formings()[surface].steps.size()); }

    auto crosses() const -> bool {
        return std::ranges::any_of(surveys_.held, [this](const Relief_survey& survey) { return surveys_.crosses(survey); });
    }

    auto joined(const std::vector<Run>& held, const Run& next) const -> bool {
        return !held.empty() && held.back().closing == next.closing && (held.back().object == next.object || (next.closing == 0U && !crosses()));
    }

    // --- [PLANNING]

    auto open(std::shared_ptr<const Program> stated) -> void;
    auto describe() -> void;
    auto accepted(const material_points& points, std::span<const material_plane> planes, const Request& wanted) const -> std::expected<void, Failure>;
    auto fitting_slots(std::size_t objects) const -> std::size_t;
    auto begin(const Request& wanted) -> std::expected<void, Failure>;

    // --- [TASKS]

    auto preparing_tasks() -> std::vector<Forming_task>;
    auto reading_tasks(const Points& stated) -> std::vector<Forming_task>;
    auto planned_tasks() -> std::vector<Forming_task>;
    auto overview_tasks(std::uint32_t entry) -> std::vector<Forming_task>;
    auto survey_tasks(std::size_t index) -> std::vector<Forming_task>;
    auto point_tasks() -> std::vector<Forming_task>;
    auto closing_task(std::size_t groups, std::size_t points) -> Forming_task;

    // --- [FORMING]

    auto overview_room() const -> double { return budget_ * (crosses() ? overview_share / static_cast<double>(entries_.size()) : tile_share); }

    auto overview() const -> Domain;
    auto spanned(void* _Nullable map, MTLSize size, MTLPixelFormat format) -> id<MTLTexture> _Nullable;
    auto surround(std::uint32_t entry) -> void;
    auto formed(id<MTLBuffer> listed, const Batch& batch, std::size_t surface, std::optional<std::size_t> raised = std::nullopt) -> id<MTLBuffer>;
    auto joining(id<MTLBuffer> into, std::map<std::size_t, id<MTLBuffer>> from, Material_batch settings) -> void;

    auto stop() -> void {
        stages_.revert();
        recorder_.storing.outcome = {};
    }

    auto forget() -> void {
        stages_.forget();
        delivery_.forget();
        relief_.forget();
        overviews_.clear();
        started_ = nil;
        seen_ = {};
        recorder_.storing.outcome = {};
    }

    auto release() -> void {
        queue_.clear();
        stages_.points.reset();
        request_ = {};
        seen_.stated.textures = {};
    }

    Domain domain_;
    Environment environment_;
    Recorder recorder_;
    Surveys surveys_{.recorder = recorder_, .environment = environment_};
    Stages stages_{recorder_, environment_, surveys_};
    graphics::materials::Seams seams_{stages_};
    graphics::materials::Delivery delivery_{seams_};
    Relief_pages relief_;
    Forming_queue queue_;
    scheduling_pace pace_;
    double budget_;
    std::vector<id<MTLTexture>> supplied_;
    id<MTLTexture> _Nullable started_{};
    std::vector<Host_object> known_{};
    std::vector<std::uint32_t> entries_{};
    std::map<std::uint32_t, Overview_maps> overviews_{};
    float coarsest_{};
    std::vector<material_sampled_stage> shown_{};
    std::uint64_t turn_{};
    std::size_t largest_{};
    std::uint64_t read_{};
    Seen_points seen_{};
    Request request_{};
    id<MTLBuffer> _Nullable objects_{};
    std::optional<Page_tables> tables_{};
    id<MTLBuffer> _Nullable range_{};
    id<MTLBuffer> _Nullable joined_{};
    std::optional<Found_values> found_{};
};

// --- [LIFETIME]

auto material_sampler::open(std::shared_ptr<const Program> stated) -> void {
    stages_.open(std::move(stated));
    surveys_.plan(*stages_.program, stages_.evaluations, stages_.formings());
    surveys_.measured = true;
}

auto material_sampler::edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure> {
    const auto prior = stages_.program;
    const auto unchanged = prior->library == stated->library ? unchanged_stages(*prior, *stated) : 0U;
    const bool same = std::exchange(domain_.owner, owner) == owner;
    const auto before = std::pair{environment_.given.relief, environment_.given.normals};
    release();
    stop();
    recorder_.queue = stated->library->queue;
    std::ranges::for_each(around, [this](Environment& next) {
        environment_ = std::move(next);
        supplied_ = maps_of(environment_);
    });
    const bool restarts = before != std::pair{environment_.given.relief, environment_.given.normals};
    const auto earlier = surveys_.held;
    open(std::move(stated));
    const bool closes_alike = seams_.stays(*prior, unchanged);
    const auto wears = [&](std::size_t node) {
        const auto definition = library().catalog->record(stages_.program->surfaces.nodes[node].stage);
        return !definition || definition->role == material_role_wear;
    };
    const auto sheltered = [&](std::size_t source) { return surveys_.measured_before(source) || std::ranges::any_of(stages_.formings()[source].nodes(), wears); };
    const auto stays = [&](const Relief_survey& survey) -> std::optional<std::size_t> {
        const auto known = std::ranges::find_if(earlier, [&](const Relief_survey& held) { return held.answers(survey); });
        const bool holds = known != earlier.end() && survey.source <= unchanged && closes_alike && !restarts && (!around || !sheltered(survey.source));
        return holds ? std::optional{static_cast<std::size_t>(known - earlier.begin())} : std::nullopt;
    };
    const auto kept = surveys_.held | std::views::transform(stays) | std::ranges::to<std::vector>();
    relief_.plan(surveys_, kept, !around);
    const bool holds = !around && kept == itself(earlier.size()) && closes_alike;
    coarsest_ = holds ? coarsest_ : 0.0F;
    std::erase_if(overviews_, [=](const auto&) { return !holds; });
    started_ = restarts ? nil : started_;
    stages_.keep_before(around || !same ? 0U : unchanged);
    describe();
    return outcome();
}

// --- [STAGES]

auto material_sampler::describe() -> void {
    const auto& nodes = stages_.program->surfaces.nodes;
    const auto& catalog = *library().catalog;
    const auto prepared = [](std::size_t node, float pitch) static {
        return material_sampled_stage{
            .node = static_cast<std::uint32_t>(node), .preparation = pitch < INFINITY ? material_preparation_prepared : material_preparation_omitted, .pitch = pitch < INFINITY ? pitch : 0.0F
        };
    };
    const auto guided = [&](std::size_t node) {
        constexpr auto widest = 2048.0F;
        return prepared(node, std::max(domain_.bounds.placement.texel, simd_reduce_max(simd_float2{relief_.levels.table.size.x, relief_.levels.table.size.y}) / widest));
    };
    const auto pitch_of = [&](std::size_t survey) {
        const auto pitches = std::views::values(overviews_) | std::views::transform([&](const Overview_maps& maps) { return survey < maps.held.size() && maps.held[survey] ? maps.pitch : INFINITY; });
        return overviews_.empty() ? 0.0F : std::ranges::max(pitches);
    };
    shown_.clear();
    std::ranges::for_each(std::views::indices(nodes.size()), [&](std::size_t node) {
        const auto exposure = surveys_.sites[node + 1U].input;
        const bool looks = exposure && surveys_.crosses(surveys_.held[*exposure]);
        const auto definition = catalog.record(nodes[node].stage);
        const bool follows = definition && graphics::materials::holds_guide(*definition);
        shown_.append_range(std::array{looks ? std::optional{prepared(node, pitch_of(*exposure))} : std::nullopt, follows ? std::optional{guided(node)} : std::nullopt} | std::views::join);
    });
    std::ranges::for_each(std::views::enumerate(surveys_.held), [&](const auto& entry) {
        const auto& [index, survey] = entry;
        shown_.insert(shown_.end(), survey.external && surveys_.crosses(survey) ? 1U : 0U, prepared(nodes.size(), pitch_of(static_cast<std::size_t>(index))));
    });
}

// --- [PLANNING]

auto material_sampler::accepted(const material_points& points, std::span<const material_plane> planes, const Request& wanted) const -> std::expected<void, Failure> {
    const auto& [places, steps, slots] = wanted.points.textures;
    const auto& output = wanted.output;
    const auto read = [&](id<MTLTexture> _Nullable texture, MTLDataType kind) {
        return library().accepts(texture, MTLTextureUsageShaderRead, kind) && texture.width == places.width && texture.height == places.height;
    };
    const auto numbers = wanted.points.objects | std::views::transform(&Material_object::slot);
    const auto pages = std::uint64_t{relief_.levels.table.count} * wanted.points.objects.size();
    std::vector<id<MTLTexture> _Nullable> outputs{output.rows};
    outputs.append_range(output.planes | std::views::transform(&Plane::texture));
    return graphics::scheduling::valid(
        {{.holds = read(places, MTLDataTypeFloat) && places.pixelFormat == MTLPixelFormatRGBA32Float && std::max(places.width, places.height) <= grid_longest_side,
             .reason = "the places of the points are an RGBA32Float texture of up to 16,384 texels a side, readable on this device"},
            {.holds = read(steps, MTLDataTypeFloat) && (steps.pixelFormat == MTLPixelFormatRGBA16Float || steps.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the steps of the points are an RGBA16Float or RGBA32Float texture of the size of the places"},
            {.holds = slots == nil || (read(slots, MTLDataTypeUInt) && slots.pixelFormat == MTLPixelFormatR32Uint),
                .reason = "the slots of the points are an R32Uint texture of the size of the places"},
            {.holds = std::isfinite(points.spacing) && points.spacing >= 0.0F, .reason = "the spacing of the points is a finite count of pixels"},
            {.holds = std::ranges::adjacent_find(numbers) == numbers.end(), .reason = "two objects of the points name the same slot"},
            {.holds = pages < std::numeric_limits<std::uint32_t>::max(), .reason = "the domain is too long at this pitch for as many objects"},
            {.holds = std::ranges::all_of(planes, std::bind_front(graphics::materials::states_lanes, std::cref(library()))),
                .reason = "a plane needs a texture and up to four lanes its properties have, each with a finite range"},
            {.holds = output.rows != nil || !planes.empty() || wanted.measures || wanted.averages, .reason = "the points are formed into a plane, rows, a measure or a mean"},
            {.holds = std::ranges::all_of(output.planes, [&](const Plane& plane) { return plane.writable(library(), wanted.points.extent()); })
                      && (output.rows == nil || (output.rows.width == places.width && output.rows.height == places.height)),
                .reason = "every plane and the rows need a writable texture on this device at the size of the points"},
            {.holds = library().rows(output.rows, output.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, supplied_, stages_.program->images, wanted.points.textures), .reason = "a plane overlaps another, the points or a material input"}});
}

auto material_sampler::fitting_slots(std::size_t objects) const -> std::size_t {
    const auto columns = std::size_t{relief_.levels.table.columns};
    const auto each = relief_.slot_bytes();
    const auto tile = static_cast<double>(stages_.tile_texels()) * static_cast<double>(stages_.tile_bytes() + sizeof(material_texel) + sizeof(Material_point));
    const auto beside = static_cast<double>(largest_ * sizeof(std::uint32_t)) + (crosses() ? overview_share * budget_ : 0.0)
                        + (environment_.given.relief == nullptr ? static_cast<double>(started_.width * started_.height * sizeof(float)) : 0.0);
    const auto room = static_cast<std::size_t>(std::max(budget_ - tile - beside, 0.0)) / std::max(each, 1UZ);
    const auto highest = std::size_t{grid_longest_side} / material_page_slot * columns;
    return each > 0U ? std::min({pieces(relief_.levels.table.count * objects, columns) * columns, room / columns * columns, highest}) : 0U;
}

auto material_sampler::begin(const Request& wanted) -> std::expected<void, Failure> {
    const auto& points = wanted.points;
    const auto extent = points.extent();
    const auto identity = [this](const Material_object& row) {
        const Host_object object{.object = row.object, .instance = row.instance, .face = row.face};
        const auto held = static_cast<std::uint32_t>(std::ranges::find(known_, object) - known_.begin());
        known_.insert(known_.end(), held == known_.size() ? 1U : 0U, object);
        return held;
    };
    entries_.assign_range(points.objects | std::views::transform(identity));
    const auto asked = surveys_.wanted;
    surveys_.ask(wanted.output.measures());
    std::ranges::for_each(asked != surveys_.wanted ? std::optional{itself(surveys_.held.size())} : std::nullopt, [this](const auto& same) {
        relief_.plan(surveys_, same, true);
        stages_.keep_before(0U);
    });
    std::erase_if(overviews_, [this](const auto& entry) { return !std::ranges::contains(entries_, entry.first); });
    largest_ = std::max(largest_, extent.width * extent.height);
    const auto side = graphics::materials::side_for(stages_, tile_share / graphics::materials::surface_share * budget_, closing_parts);
    const auto rows = wanted.output.read();
    const bool alike = std::exchange(read_, rows) == rows && side == stages_.side;
    std::ranges::for_each(side != stages_.side ? std::optional{side} : std::nullopt, [this](std::uint32_t across) { stages_.resize(across); });
    std::ranges::for_each(alike ? std::nullopt : std::optional{&delivery_}, &graphics::materials::Delivery::forget);
    const auto slots = fitting_slots(known_.size());
    std::ranges::for_each(slots != relief_.slots.held.size() ? std::optional{slots} : std::nullopt, [this](std::size_t most) { relief_.reserve(most); });
    const bool held = points.contents != 0U && seen_.whole && seen_.stated.alike(points) && seen_.extent.width == extent.width && seen_.extent.height == extent.height;
    seen_ = held ? std::move(seen_) : Seen_points{};
    seen_.stated = points;
    seen_.extent = extent;
    objects_ = recorder_.storing.copy(points.objects);
    range_ = wanted.measures ? recorder_.storing.copy(std::array{graphics::materials::unmeasured()}) : nil;
    found_.reset();
    auto made = preparing_tasks();
    made.append_range(held ? std::vector<Forming_task>{} : reading_tasks(points));
    made.push_back({.run = [this] { queue_.add(planned_tasks()); }, .work = work_of(static_cast<double>(largest_), count()), .expands = true, .waits = true});
    queue_.restart(std::move(made));
    request_ = wanted;
    return relief_.slot_bytes() > 0U && slots < entries_.size()
               ? failure(Cause::out_of_memory, std::format("{} surfaces need relief of their own and the sampler may hold {:.0f} MB", entries_.size(), budget_ / 0x1p20))
               : recorder_.storing.outcome;
}

auto material_sampler::write(const material_points& points, std::span<const material_plane> planes, const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure> {
    const bool continues = !queue_.empty() && wanted == request_;
    const auto begun = continues ? std::expected<void, Failure>{} : accepted(points, planes, wanted).and_then([&] { return contain([&] { return begin(wanted); }); });
    const auto refused = [this](const Failure& cause) -> std::expected<void, Failure> {
        release();
        return std::unexpected{cause};
    };
    return begun.and_then([&] { return queue_.advance(*stages_.program, work_of(largest_piece, count()), progress); }).or_else(refused).transform([this] {
        return std::exchange(found_, std::nullopt);
    });
}

// --- [READING]

auto material_sampler::preparing_tasks() -> std::vector<Forming_task> {
    const auto normals = borrowed(environment_.given.normals);
    const auto integrate = [=, this] {
        const auto& size = relief_.levels.table.size;
        auto bounds = domain_.bounds;
        bounds.width = static_cast<std::uint32_t>(normals.width);
        bounds.height = static_cast<std::uint32_t>(normals.height);
        const Domain over{
            .bounds = bounds,
            .relief = {.texel_size = {size.x / static_cast<float>(bounds.width), size.y / static_cast<float>(bounds.height)}, .across = bounds.across, .down = bounds.down},
        };
        Recorder own{.domain = over, .queue = recorder_.queue, .storing = recorder_.storing, .send = recorder_.send};
        started_ = graphics::materials::place(own, environment_).relief;
        recorder_.storing.outcome = own.storing.outcome;
    };
    std::vector<Forming_task> made(stages_.evaluations.prepared() ? 0U : 1U, stages_.evaluations.preparing(queue_));
    const bool integrates = environment_.given.relief == nullptr && normals != nil && started_ == nil;
    started_ = environment_.given.relief != nullptr ? borrowed(environment_.given.relief) : started_;
    made.insert(made.end(), integrates ? 1U : 0U, Forming_task{.run = integrate, .undone = [this] { started_ = nil; }, .work = static_cast<double>(normals.width * normals.height)});
    return made;
}

auto material_sampler::reading_tasks(const Points& stated) -> std::vector<Forming_task> {
    const auto extent = stated.extent();
    const auto pass = [=, this, textures = std::vector<id<MTLTexture> _Nullable>(std::from_range, stated.textures)](std::string kernel, std::vector<Argument> arguments) {
        arguments.push_back(
            {.slot = 0U, .value = bytes(Material_batch{.first = 0U, .count = 0U, .objects = static_cast<std::uint32_t>(seen_.stated.objects.size()), .spacing = seen_.stated.spacing})});
        arguments.push_back({.slot = 1U, .value = Range{.buffer = objects_}});
        recorder_.enqueue({.kernel = {.name = std::move(kernel)}, .grid = extent, .textures = textures, .arguments = std::move(arguments)});
    };
    const auto counts = std::make_shared<std::array<id<MTLBuffer> _Nullable, 2U>>();
    const auto counted = [=, this] {
        *counts = {recorder_.storing.copy(std::vector<std::uint32_t>(closing_runs * seen_.stated.objects.size())), recorder_.storing.copy(std::vector<std::uint32_t>(material_page_keys))};
        auto table = relief_.levels.table;
        table.bias = Page_levels::usual_bias;
        pass("material_points_counted",
            {{.slot = 2U, .value = Range{.buffer = counts->front()}}, {.slot = 3U, .value = Range{.buffer = counts->back()}}, {.slot = material_pages_buffer, .value = bytes(table)}});
    };
    const auto noted = [=, this] {
        const auto numbers = [](id<MTLBuffer> buffer) static { return viewed(static_cast<const std::uint32_t*>(buffer.contents), buffer.length / sizeof(std::uint32_t)); };
        const auto stated = static_cast<std::uint32_t>(entries_.size());
        const auto runs = std::views::enumerate(numbers(counts->front()) | std::views::take(closing_runs * stated));
        seen_.runs = std::ranges::fold_left(runs, std::vector<Run>{}, [=](std::vector<Run> held, const auto& entry) {
            const auto index = static_cast<std::uint32_t>(std::get<0>(entry));
            held.push_back({.object = index % stated, .closing = index / stated, .first = held.empty() ? 0U : held.back().end(), .count = std::get<1>(entry)});
            return held;
        });
        auto keys = numbers(counts->back()) | std::views::filter([](std::uint32_t key) static { return key != 0U; }) | std::ranges::to<std::vector>();
        std::ranges::sort(keys);
        keys.erase(std::ranges::unique(keys).begin(), keys.end());
        seen_.pages.assign_range(keys | std::views::transform([this](std::uint32_t key) {
            auto page = relief_.levels.page_of(key);
            page.object = entries_[page.object];
            return page;
        }));
    };
    const auto gathered = [=, this] {
        const auto starts = seen_.runs | std::views::transform(&Run::first) | std::ranges::to<std::vector>();
        seen_.targets = recorder_.storing.room<std::uint32_t>(seen_.runs.back().end());
        pass("material_points_gathered",
            {{.slot = 2U, .value = Range{.buffer = recorder_.storing.copy(starts)}},
                {.slot = 3U, .value = Range{.buffer = seen_.targets}},
                {.slot = material_pages_buffer, .value = bytes(relief_.levels.table)}});
    };
    const auto texels = static_cast<double>(extent.width * extent.height);
    return {{.run = counted, .settled = noted, .work = texels}, {.run = gathered, .settled = [this] { seen_.whole = true; }, .work = texels, .waits = true}};
}

// --- [PREPARING]

auto material_sampler::planned_tasks() -> std::vector<Forming_task> {
    relief_.choose(relief_.slots.held.empty() ? std::span<const Page>{} : std::span<const Page>{seen_.pages}, ++turn_);
    tables_ = relief_.tables(entries_);
    std::vector<Forming_task> made{};
    const auto shown = seen_.runs | std::views::filter([](const Run& run) static { return run.count > 0U; }) | std::views::transform(&Run::object) | std::ranges::to<std::set<std::uint32_t>>();
    const auto unseen = [this](std::uint32_t object) { return !overviews_.contains(entries_[object]) && (crosses() || seams_.pitch() < INFINITY); };
    std::ranges::for_each(shown | std::views::filter(unseen), [&](std::uint32_t object) { made.append_range(overview_tasks(object)); });
    std::ranges::for_each(std::views::indices(surveys_.held.size()), [&](std::size_t index) { made.append_range(survey_tasks(index)); });
    made.append_range(point_tasks());
    return made;
}

auto material_sampler::overview() const -> Domain {
    constexpr auto surveyed_bytes = 64.0;
    const auto storm = surveys_.pitch();
    const bool carries = storm <= 0.0F || std::ranges::any_of(surveys_.held, [this](const Relief_survey& survey) { return surveys_.crosses(survey) && !surveys_.requests_of(survey).weathering; });
    const auto texel = surveyed_bytes + static_cast<double>(sizeof(simd_float4) * supplied_.size());
    const auto fitting = static_cast<float>(std::sqrt(domain_.all().texels() * texel / overview_room())) * domain_.bounds.placement.texel;
    const auto wanted = std::max(carries ? 0.0F : storm, fitting);
    return domain_.at_pitch(std::max({crosses() ? wanted : seams_.pitch(), domain_.bounds.placement.texel, coarsest_}));
}

auto material_sampler::spanned(void* _Nullable map, MTLSize size, MTLPixelFormat format) -> id<MTLTexture> _Nullable {
    return filled(borrowed(map))
        .transform([&](id<MTLTexture> given) {
            const id<MTLTexture> into = recorder_.image(format, size);
            const bool counts = graphics::materials::pixel_type(format) == MTLDataTypeUInt;
            recorder_.enqueue({
                .kernel = {.name = plane_kernel("material_map_spanned", format)},
                .grid = size,
                .textures = {into, given},
                .arguments = counts ? std::vector<Argument>{} : std::vector<Argument>{{.slot = material_pages_buffer, .value = bytes(relief_.levels.table)}},
            });
            return into;
        })
        .value_or(nil);
}

auto material_sampler::overview_tasks(std::uint32_t entry) -> std::vector<Forming_task> {
    constexpr auto least_side = std::int64_t{32};
    auto over = overview();
    over.owner = known_[entries_[entry]];
    const bool surveyed = crosses();
    const auto maps = std::make_shared<std::vector<id<MTLTexture>>>();
    const auto bake = std::make_shared<std::unique_ptr<material_bake>>();
    const auto span = [=, this] {
        auto around = environment_;
        around.given.relief = (__bridge void*)started_;
        around.given.normals = nullptr;
        maps->clear();
        const auto keep = [&](void* _Nullable& held, MTLPixelFormat format) {
            const auto map = spanned(held, over.raster, format);
            maps->append_range(filled(map));
            held = (__bridge void*)map;
        };
        std::ranges::for_each(given_maps, [&](auto member) { keep(around.given.*member, member == &material_given::relief ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float); });
        keep(around.given.regions, MTLPixelFormatR32Uint);
        *bake = std::make_unique<material_bake>(stages_.program, over, std::move(around), overview_room(), pace_, surveyed);
    };
    const auto look = [=, this](Progress progress) -> std::expected<bool, Failure> {
        const auto adopt = [&](const material_bake* made) {
            const auto shared = std::views::zip_transform(
                [this](const Relief_survey& own, const Relief_survey& found) { return surveys_.crosses(own) ? found.around : std::nullopt; }, surveys_.held, made->surveys.held);
            overviews_[entries_[entry]] = {.pitch = over.bounds.placement.texel, .held = shared | std::ranges::to<std::vector>(), .cuts = made->seams.cuts};
            bake->reset();
            maps->clear();
            return true;
        };
        const auto refused = [&](const Failure& cause) -> std::expected<bool, Failure> {
            const bool coarser = std::min(over.extent.x, over.extent.y) >= 2 * least_side;
            const auto retry = [&] {
                coarsest_ = 2.0F * over.bounds.placement.texel;
                coarser ? queue_.add(overview_tasks(entry)) : void(overviews_[entries_[entry]] = {.pitch = INFINITY});
                return true;
            };
            return cause.cause == Cause::out_of_memory ? std::expected<bool, Failure>{retry()} : std::unexpected{cause};
        };
        auto& held = **bake;
        const auto advanced = surveyed ? held.survey(held.domain.all(), progress).transform([&] { return held.finished(); }) : held.look(progress);
        return advanced.transform([&](bool whole) { return whole && adopt(&held); }).or_else(refused);
    };
    return {{.run = span, .work = over.all().texels()}, {.alone = look, .work = work_of(over.all().texels(), count())}};
}

auto material_sampler::survey_tasks(std::size_t index) -> std::vector<Forming_task> {
    const auto source = surveys_.held[index].source;
    const auto mesh = borrowed(environment_.given.mesh);
    auto& own = relief_.surveys[index];
    std::vector<Forming_task> made{};
    const auto run_of = [this](const Page& page) { return std::pair{relief_.levels.closing(page), static_cast<std::uint32_t>(std::ranges::find(entries_, page.object) - entries_.begin())}; };
    const auto prepared = [&](const std::function<Page_map&(graphics::materials::Survey_pages&)>& map, const auto& tasks) {
        auto pages = relief_.unprepared(map(own));
        std::ranges::stable_sort(pages, {}, run_of);
        std::ranges::for_each(pages.empty() ? std::nullopt : std::optional{relief_.records(pages, entries_)}, [&](id<MTLBuffer> records) {
            made.append_range(tasks(pages, records));
            made.push_back({.run = [] static {}, .settled = [=, this] { relief_.mark(map(relief_.surveys[index]), pages); }});
        });
    };
    const auto raised = [&](const std::vector<Page>& pages, id<MTLBuffer> records) {
        const auto listed = [&](std::vector<Run> held, const Page& page) {
            const auto [closing, object] = run_of(page);
            const Run next{.object = object, .closing = closing, .first = held.empty() ? 0U : held.back().end()};
            held.insert(held.end(), joined(held, next) ? 0U : 1U, next);
            held.back().count += page_texels;
            return held;
        };
        return batches_of(std::ranges::fold_left(pages, std::vector<Run>{}, listed), stages_.side) | std::views::transform([&](const Batch& batch) {
            return Forming_task{
                .run =
                    [=, this] {
                        const id<MTLBuffer> state = formed(records, batch, source, index);
                        recorder_.enqueue(stages_.at_points(
                            Recorder::pass({.name = "material_pages_raised"}, batch.tile, {relief_.surveys[index].heights->texture}, {{3U, state}}, domain_.region(batch.tile, stages_.side))));
                    },
                .work = work_of(batch.run.count, source)
            };
        }) | std::ranges::to<std::vector>();
    };
    std::ranges::for_each(own.heights, [&](const Page_map&) { prepared([](graphics::materials::Survey_pages& held) static -> Page_map& { return *held.heights; }, raised); });
    std::ranges::for_each(std::views::indices(own.measures.size()), [&](std::size_t measure) {
        prepared([=](graphics::materials::Survey_pages& held) -> Page_map& { return held.measures[measure].map; },
            [&](const std::vector<Page>& pages, id<MTLBuffer> records) {
                return std::vector{
                    Forming_task{.run = [=, this, count = pages.size()] { relief_.measure(index, measure, records, count, *tables_, mesh); }, .work = static_cast<double>(pages.size() * page_texels)}
                };
            });
    });
    return made;
}

// --- [FORMING]

auto material_sampler::surround(std::uint32_t entry) -> void {
    const auto bit = [](std::uint32_t slot, bool holds) static { return static_cast<std::uint32_t>(holds) << slot; };
    const auto overview = overviews_.find(entries_[entry]);
    seams_.cuts = overview != overviews_.end() ? overview->second.cuts : std::array<graphics::materials::Tile_seam, 2U>{};
    std::ranges::for_each(std::views::zip(surveys_.held, relief_.surveys, std::views::iota(0UZ)), [&](const auto& pair) {
        const auto& [survey, pages, index] = pair;
        const auto requests = surveys_.requests_of(survey);
        const auto& given = requests.supplied;
        const auto found = overview != overviews_.end() && index < overview->second.held.size() ? overview->second.held[index].value_or(Exposure_maps{}) : Exposure_maps{};
        const Exposure_maps around{
            .sky = pages.sky ? pages.measures[*pages.sky].map.texture : borrowed(given.sky),
            .curvature = borrowed(given.curvature),
            .ground = found.ground,
            .runoff = given.runoff != nullptr ? borrowed(given.runoff) : found.runoff,
            .regions = given.regions != nullptr ? borrowed(given.regions) : found.regions,
            .heights = requests.finest > 0.0F ? pages.heights->texture : nil,
            .washed = found.washed,
            .soil = found.soil,
            .unworn = found.unworn != nil || found.ground == nil ? found.unworn : found.heights,
            .finest = requests.finest,
            .lane = found.lane,
            .windowed = bit(material_surrounding_sky, pages.sky.has_value()),
        };
        const auto maps = std::array{around.sky, around.curvature, around.ground, around.runoff, around.regions, around.washed, around.soil};
        const bool stated = requests.finest > 0.0F || std::ranges::any_of(maps, [](id<MTLTexture> _Nullable map) static { return map != nil; });
        survey.around = stated ? std::optional{around} : std::nullopt;
        survey.covered = domain_.all();
        survey.mapped = domain_.all();
        std::ranges::for_each(std::views::zip(survey.fields, pages.fields), [&](const auto& field) { std::get<0>(field).map = pages.measures[std::get<1>(field)].map.texture; });
    });
}

auto material_sampler::formed(id<MTLBuffer> listed, const Batch& batch, std::size_t surface, std::optional<std::size_t> raised) -> id<MTLBuffer> {
    const auto& [textures, objects, spacing, contents] = seen_.stated;
    const id<MTLBuffer> made = stages_.scratch_buffer("points", sizeof(Material_point) * stages_.tile_texels());
    const Material_batch settings{.first = batch.run.first, .count = batch.run.count, .objects = static_cast<std::uint32_t>(objects.size()), .spacing = spacing};
    auto table = relief_.levels.table;
    table.bias = raised ? 0.0F : table.bias;
    auto points = tables_->arguments(table);
    points.push_back({.slot = material_points_buffer, .value = Range{.buffer = made}});
    auto listing = Recorder::pass({.name = raised ? "material_pages_listed" : "material_points_listed"},
        batch.tile,
        raised ? std::vector<id<MTLTexture> _Nullable>{} : std::vector<id<MTLTexture> _Nullable>(std::from_range, textures),
        {{1U, listed}, {3U, objects_}},
        domain_.region(batch.tile, stages_.side));
    listing.arguments.push_back({.slot = 0U, .value = bytes(settings)});
    listing.arguments.append_range(points);
    recorder_.enqueue(listing);
    surround(batch.run.object);
    std::ranges::for_each(raised, [this](std::size_t index) { surveys_.held[index].forget(); });
    stages_.placement = graphics::materials::Placement_maps{.relief = started_};
    stages_.points = graphics::materials::Stage_points{.arguments = std::move(points), .closing = batch.run.closing};
    return seams_.form(batch.tile, surface);
}

auto material_sampler::point_tasks() -> std::vector<Forming_task> {
    const auto points = seen_.runs.empty() ? 0U : seen_.runs.back().end();
    const auto listed = [this](std::vector<Run> held, const Run& run) {
        const bool follows = joined(held, run);
        held.insert(held.end(), follows ? 0U : 1U, run);
        held.back().count += follows ? run.count : 0U;
        return held;
    };
    const auto batches = batches_of(std::ranges::fold_left(seen_.runs, std::vector<Run>{}, listed), stages_.side);
    const auto held = static_cast<double>(relief_.slots.held.size() * relief_.slot_bytes()) + (crosses() ? overview_share * budget_ : 0.0) + static_cast<double>(largest_ * sizeof(std::uint32_t));
    const auto contents = seen_.stated.contents != 0U ? seen_.stated.contents : turn_ << 1U | 1U;
    stages_.keep(
        {.first = {.x = std::bit_cast<std::int64_t>(contents), .y = std::bit_cast<std::int32_t>(seen_.stated.spacing)}, .size = {.x = points, .y = 1}}, 1U, (1.0 - tile_share) * budget_ - held);
    std::size_t groups{};
    auto made = batches | std::views::transform([&](const Batch& batch) {
        const auto group = std::exchange(groups, groups + pieces(batch.run.count, material_points_together));
        return Forming_task{
            .run =
                [=, this] {
                    stages_.keeping = true;
                    const id<MTLBuffer> state = formed(seen_.targets, batch, count());
                    stages_.keeping = false;
                    delivery_.write(request_.output, state, batch.tile, batch.tile, {});
                    std::ranges::for_each(filled(range_), [&](id<MTLBuffer> range) { delivery_.note(batch.tile, state, range); });
                    std::ranges::for_each(filled(joined_), [&](id<MTLBuffer> joined) { joining(joined, {{3U, state}}, {.first = static_cast<std::uint32_t>(group), .count = batch.run.count}); });
                },
            .work = work_of(batch.run.count, count())
        };
    }) | std::ranges::to<std::vector>();
    joined_ = request_.averages && points > 0U ? recorder_.storing.room<material_texel>(groups, MTLResourceStorageModeShared) : nil;
    made.push_back(closing_task(groups, points));
    return made;
}

auto material_sampler::joining(id<MTLBuffer> into, std::map<std::size_t, id<MTLBuffer>> from, Material_batch settings) -> void {
    const bool lists = from.contains(3U);
    from.emplace(1U, into);
    graphics::scheduling::Pass pass{
        .kernel = {.name = "material_joined"},
        .grid = MTLSizeMake(pieces(settings.count, material_points_together), 1U, 1U),
        .arguments = from | std::views::transform([](const auto& held) static { return Argument{.slot = held.first, .value = Range{.buffer = held.second}}; }) | std::ranges::to<std::vector>(),
        .weight = material_points_together,
    };
    pass.arguments.push_back({.slot = 0U, .value = bytes(settings)});
    recorder_.enqueue(lists ? stages_.at_points(std::move(pass)) : pass);
}

auto material_sampler::closing_task(std::size_t groups, std::size_t points) -> Forming_task {
    const auto mean = std::make_shared<id<MTLBuffer> _Nullable>();
    const auto reduced = [groups, this](id<MTLBuffer> all) {
        return data::outcomes::iterate(std::pair{all, groups}, [this](const std::pair<id<MTLBuffer>, std::size_t>& held) {
            const auto [texels, count] = held;
            const auto reduce = [&, left = pieces(count, material_points_together)] {
                const id<MTLBuffer> into = recorder_.storing.room<material_texel>(left, MTLResourceStorageModeShared);
                joining(into, {{4U, texels}}, {.count = static_cast<std::uint32_t>(count)});
                return std::pair{into, left};
            };
            return count > 1U ? std::optional{reduce()} : std::nullopt;
        }).first;
    };
    const auto settled = [=, this] {
        const auto averaged = [&](id<MTLBuffer> held) {
            auto texel = *static_cast<const material_texel*>(held.contents);
            texel.coverage /= static_cast<float>(points);
            return texel;
        };
        found_ = Found_values{
            .measure =
                filled(range_).transform([](id<MTLBuffer> range) static { return graphics::materials::measured(*static_cast<const Texel_range*>(range.contents)); }).value_or(material_measure{}),
            .mean = filled(*mean).transform(averaged).value_or(material_texel{}),
        };
        stages_.finish_keeping();
        describe();
        release();
    };
    return {.run = [=, this] { *mean = filled(joined_).transform(reduced).value_or(nil); }, .settled = settled};
}

// --- [SURFACES]

auto graphics::materials::open_sampler(const Sampled_surface& surface, std::uint64_t memory, scheduling_pace pace)
    -> std::expected<std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>, Failure> {
    auto plain = surface;
    plain.domain.padding = 0U;
    std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>> sampler{new material_sampler{plain, static_cast<double>(memory > 0U ? memory : usual_memory), pace}};
    const auto outcome = sampler->outcome();
    return outcome.transform([&] { return std::move(sampler); });
}

auto graphics::materials::edit_sampler(material_sampler& sampler, const Sampled_surface& surface) -> std::expected<void, Failure> { return sampler.edit(surface.program, surface.owner, std::nullopt); }

auto graphics::materials::form_rows(material_sampler& sampler, const material_points& points, id<MTLTexture> rows, std::uint64_t row_mask, Progress progress) -> std::expected<void, Failure> {
    return sampler.write(points, {}, {.points = points_of(points, sampler.domain().owner), .output = {.rows = rows, .row_mask = row_mask}}, progress).transform([](const auto&) static {});
}

// --- [INTERFACE]

auto material_sampler_create(material_program* program,
    const material_instance* _Nullable instance,
    const material_domain* domain,
    const material_environment* _Nullable environment,
    uint64_t memory,
    scheduling_pace pace,
    material_sampler* _Nullable* _Nonnull sampler,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto around = environment != nullptr ? *environment : material_environment{};
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, *domain, around)
            .and_then([&] { return instanced(program->state, numbers); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return graphics::materials::open_sampler({.program = std::move(stated), .owner = owner_of(numbers), .domain = *domain, .environment = Environment{around}}, memory, pace);
            })
            .transform([&](auto made) { *sampler = made.release(); });
    }));
}

auto material_sampler_edit(material_sampler* sampler,
    material_program* program,
    const material_instance* _Nullable instance,
    const material_environment* _Nullable environment,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto around = data::outcomes::borrowed(environment);
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, sampler->domain().bounds, around.value_or(material_environment{}))
            .and_then([&] { return instanced(program->state, numbers); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return sampler->edit(std::move(stated), owner_of(numbers), around.transform([](const material_environment& next) static { return Environment{next}; }));
            });
    }));
}

auto material_sampler_write(material_sampler* sampler,
    const material_points* points,
    const material_plane* _Nullable planes,
    size_t plane_count,
    void* _Nullable rows,
    uint64_t row_mask,
    uint32_t parts,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    material_measure* _Nullable measure,
    material_texel* _Nullable mean,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto stated = viewed(planes, plane_count);
        const Request wanted{
            .points = points_of(*points, sampler->domain().owner),
            .output = Output::over(sampler->library(), {.planes = planes, .plane_count = plane_count, .rows = rows, .row_mask = row_mask}),
            .measures = measure != nullptr,
            .averages = mean != nullptr,
        };
        return sampler->write(*points, stated, wanted, {.parts = parts, .cancelled = cancelled, .share = share}).transform([&](const std::optional<Found_values>& found) {
            std::ranges::for_each(found, [&](const Found_values& values) {
                std::ranges::for_each(data::outcomes::borrowed(measure), [&](material_measure& into) { into = values.measure; });
                std::ranges::for_each(data::outcomes::borrowed(mean), [&](material_texel& into) { into = values.mean; });
            });
        });
    }));
}

auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        constexpr auto side = 512UZ;
        const auto& library = *program->state->library;
        const auto size = MTLSizeMake(std::clamp(count, 1UZ, side), std::clamp(pieces(count, side), 1UZ, side), 1U);
        const auto texels = static_cast<std::uint32_t>(std::clamp(std::ceil(program->state->width() / footprint), 1.0F, 0x1p31F));
        const material_domain domain{.placement = {.texel = footprint}, .width = texels, .height = texels, .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp};
        Storing storing{.memory = library.queue->memory()};
        const auto image = [&] { return storing.kept([&] { return texture(storing.memory, {.format = MTLPixelFormatRGBA32Float, .extent = size}, MTLResourceStorageModeShared); }); };
        const std::array planes{image(), image(), image()};
        const auto& [places, steps, output] = planes;
        const auto sampled = [&](const auto& sampler) {
            const auto asked = viewed(points, count);
            void* const destination = values;
            const auto result = viewed(static_cast<std::byte*>(destination), count * sizeof(packed_float4));
            const material_plane plane{.texture = (__bridge void*)output, .lanes = {{.property = property}}};
            const material_points seen{.places = (__bridge void*)places, .steps = (__bridge void*)steps};
            const Request wanted{.points = points_of(seen, {}), .output = Output::over(library, {.planes = &plane, .plane_count = 1U})};
            std::vector<simd_float4> held(size.width * size.height, simd_float4{footprint, 0.0F, 0.0F, footprint});
            graphics::materials::fill(steps, std::as_bytes(std::span{held}));
            return data::outcomes::each(std::views::indices(pieces(count, held.size())), [&](std::size_t index) {
                const auto first = index * held.size();
                const auto given = asked.subspan(first, std::min(held.size(), count - first));
                std::ranges::fill(held, simd_float4{});
                std::ranges::transform(given, held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                graphics::materials::fill(places, std::as_bytes(std::span{held}));
                return sampler->write(seen, std::span{&plane, 1UZ}, wanted, {}).transform([&](const auto&) {
                    graphics::materials::read(output, std::as_writable_bytes(std::span{held}));
                    std::ranges::copy(std::as_bytes(std::span{held}.first(given.size())), result.subspan(first * sizeof(packed_float4)).begin());
                });
            });
        };
        const auto opened = [&] {
            return graphics::materials::open_sampler({.program = program->state, .domain = domain, .environment = Environment{material_environment{}}}, 0U, scheduling_pace_shared);
        };
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
                                                                  : storing.outcome.and_then([&] { return validate_sampling(*program->state, domain, {}); }).and_then(opened).and_then(sampled);
    }));
}

auto material_sampler_stages_read(const material_sampler* sampler, const material_sampled_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    const auto held = sampler->stages_read();
    *stages = held.data();
    return held.size();
}

auto material_sampler_destroy(material_sampler* _Nullable sampler) noexcept -> void { std::default_delete<material_sampler>{}(sampler); }

#pragma clang assume_nonnull end
