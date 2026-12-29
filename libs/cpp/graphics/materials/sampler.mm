#include "sampler.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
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
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/sampling/pages.hxx"
#include "graphics/scheduling/transients.hxx"

#pragma clang assume_nonnull begin

using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Range;
using graphics::scheduling::Storing;
using graphics::scheduling::texture;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto usual_memory = std::uint64_t{1U} << 28U;
constexpr auto tile_share = 0.375;
constexpr auto overview_share = 0.25;
constexpr auto closing_parts = 4U;
constexpr auto closing_runs = 1U << 2U;
constexpr auto tile_columns = 64U;
constexpr auto page_texels = std::uint32_t{material_page_slot} * material_page_slot;

// --- [TYPES] ---------------------------------------------------------------------------

struct Points {
    std::array<id<MTLTexture> _Nullable, 3U> textures{};
    std::vector<material_sampled_object> objects{};
    float spacing{};
    std::uint64_t contents{};
    id<MTLTexture> _Nullable depths{};

    auto extent() const -> MTLSize { return MTLSizeMake(textures.front().width, textures.front().height, 1U); }

    auto alike(const Points& other) const -> bool {
        return std::ranges::equal(std::as_bytes(std::span{objects}), std::as_bytes(std::span{other.objects})) && std::is_eq(spacing <=> other.spacing) && contents == other.contents;
    }

    auto operator==(const Points& other) const -> bool { return textures == other.textures && depths == other.depths && alike(other); }
};

struct Request {
    Points points{};
    Output output{};
    bool averages{};
    bool identifying{};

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

struct Gathered_points {
    std::vector<Run> runs;
    std::vector<Page> pages;
    id<MTLBuffer> targets;
};

struct Seen_points {
    Points stated{};
    MTLSize extent{};
    std::optional<Gathered_points> gathered{};

    auto updated(const Points& points, MTLSize size) && -> Seen_points {
        const bool same = points.contents != 0U && extent.width == size.width && extent.height == size.height && stated.alike(points);
        return {.stated = points, .extent = size, .gathered = same ? std::move(gathered) : std::nullopt};
    }
};

struct Overview_maps {
    float pitch{};
    std::vector<std::optional<Exposure_maps>> held{};
    std::array<Tile_seam, 2U> cuts{};
};

struct Found_values {
    material_measure measure{};
    material_texel mean{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto points_of(const material_points& stated, Host_object owner, id<MTLTexture> _Nullable depths = nil) -> Points {
    const auto count = stated.slots == nullptr ? std::min(stated.object_count, 1UZ) : stated.object_count;
    auto objects = data::outcomes::borrowed(stated.objects, count) | std::ranges::to<std::vector>();
    const bool named = !objects.empty() && stated.slots != nullptr;
    objects.resize(named ? objects.size() : 1U, material_sampled_object{.slot = 0U, .object = owner.object, .instance = owner.instance, .face = owner.face});
    std::ranges::sort(objects, {}, &material_sampled_object::slot);
    return {
        .textures = {id<MTLTexture>{stated.places}, id<MTLTexture>{stated.steps}, named ? id<MTLTexture>{stated.slots} : nil},
        .objects = std::move(objects),
        .spacing = stated.spacing > 0.0F ? stated.spacing : 1.0F,
        .contents = stated.contents,
        .depths = depths
    };
}

auto itself(std::size_t count) -> std::vector<std::optional<std::size_t>> {
    return std::views::indices(count) | std::views::transform([](std::size_t index) static { return std::optional{index}; }) | std::ranges::to<std::vector>();
}

auto pieces(std::size_t count, std::size_t each) -> std::size_t { return (count + each - 1U) / each; }

auto after(const std::vector<Run>& runs) -> std::uint32_t { return runs.empty() ? 0U : runs.back().end(); }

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
    const auto closes = [](shading_texture_wrap wrap) static { return wrap == shading_texture_wrap_clamp || wrap == shading_texture_wrap_periodic; };
    return validate_program(program, over).and_then([&] { return validate_domain(library, over, around, true); }).and_then([&] {
        return scheduling::valid(
            {{.holds = domain.positions == nullptr && domain.charts == nullptr && domain.slots == nullptr, .reason = "each call of a sampler supplies its points and slots"},
                {.holds = closes(domain.across) && closes(domain.down), .reason = "the domain of a sampler repeats or ends at its edges"},
                {.holds = Page_levels{domain}.closes(), .reason = "the domain of a sampler is longer than its relief can be prepared at this pitch"},
                {.holds = around.passes.outline == nullptr, .reason = "a sampler takes no outline"}});
    });
}

// --- [TYPES] ---------------------------------------------------------------------------

class Sampler : public Formation {
public:
    Sampler(const Sampled_surface& surface, double bytes, scheduling_pace paced)
        : Formation{
              std::make_shared<Recorder>(surface.program->library->queue, paced), surface.program, {.bounds = surface.domain, .owner = surface.owner, .spatial = surface.spatial}, surface.environment
          },
          relief_{*recorder, surface.domain},
          budget_{bytes} {
        stages.parts = closing_parts;
        relief_.levels.table.closing = {seams.strip(0U), seams.strip(1U)};
        relief_.plan(surveys, {});
        describe();
    }

    auto edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure>;

    auto write(const material_points& points, std::span<const material_plane> planes, const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure>;

    auto stages_read() const -> std::span<const material_sampled_stage> { return shown_; }

private:
    auto library() const -> const Library& { return *stages.program->library; }

    auto crosses() const -> bool {
        return std::ranges::any_of(surveys.held, [this](const Relief_survey& survey) { return surveys.crosses(survey); });
    }

    auto risen() const -> id<MTLTexture> _Nullable { return stages.placement.value_or(Placement_maps{}).relief; }

    MEANING("Bytes it holds beside a tile and its pages") auto beside() const -> double {
        const id<MTLTexture> _Nullable normals = environment.normals();
        return static_cast<double>(largest_ * sizeof(std::uint32_t) + normals.width * normals.height * sizeof(float)) + stages.evaluations.held_bytes().kept
               + (crosses() ? overview_share * budget_ : 0.0);
    }

    MEANING("Runs with one more, which goes on from the last where one tile can take points of both") auto merged(std::vector<Run> held, const Run& next) const -> std::vector<Run> {
        const bool follows = !held.empty() && held.back().closing == next.closing && (held.back().object == next.object || (next.closing == 0U && !crosses()));
        held.insert(held.end(), follows ? 0U : 1U, next);
        held.back().count += follows ? next.count : 0U;
        return held;
    }

    // --- [PLANNING]

    auto describe() -> void;
    auto accepted(const material_points& points, std::span<const material_plane> planes, const Request& wanted) const -> std::expected<void, Failure>;
    auto fitting_slots() const -> std::optional<std::size_t>;
    auto begin(const Request& wanted) -> std::expected<void, Failure>;
    auto advance(Progress progress) -> std::expected<void, Failure>;
    auto undone(const Failure& cause) -> std::expected<void, Failure>;

    // --- [TASKS]

    MEANING("All of a call: what lies under the surface, its points, then what they need") auto opening_tasks() -> std::vector<Task>;
    auto read_points() -> void;
    MEANING("The looks no earlier call made, one after another, then the pages and points that stand on them") auto planned_tasks() -> std::vector<Task>;
    auto overview_tasks(std::uint32_t entry) -> std::vector<Task>;
    auto forming_tasks() -> std::vector<Task>;
    auto page_tasks(std::size_t index) -> std::vector<Task>;
    auto point_tasks() -> std::vector<Task>;

    // --- [FORMING]

    auto overview_room() const -> double { return budget_ * (crosses() ? overview_share / static_cast<double>(entries_.size()) : tile_share); }

    auto overview() const -> Domain;
    MEANING("Looks at half as many texels a side from now on, where that still tells something") auto coarsen() -> bool;
    MEANING("Ends a look. Pages that stood on one at another pitch are prepared anew") auto stand(std::uint32_t named, Overview_maps found) -> void;
    auto surround(std::uint32_t entry) -> void;
    auto laid(id<MTLBuffer> listed, const Batch& batch, std::optional<std::size_t> raised = std::nullopt) -> Tile;
    auto join(id<MTLBuffer> into, id<MTLBuffer> from, std::size_t slot, material_sampling_batch settings, const Tile& tile) -> void;
    auto averaged(id<MTLBuffer> joined, std::size_t groups, std::size_t points) -> material_texel;

    auto forget() -> void {
        stages.forget();
        delivery.forget();
        relief_.forget();
        overviews_.clear();
        seen_ = {};
        recorder->storing.outcome = {};
    }

    auto release() -> void {
        recorder->clear();
        request_ = {};
        seen_.stated.textures = {};
        seen_.stated.depths = nil;
    }

    Relief_pages relief_;
    double budget_;
    std::vector<Host_object> known_{};
    std::vector<std::uint32_t> entries_{};
    std::map<std::uint32_t, Overview_maps> overviews_{};
    std::map<std::uint32_t, float> stood_ MEANING("Pitch of the look the pages of an object stand on"){};
    std::optional<std::uint32_t> looking_ MEANING("Object looked at now"){};
    float coarsest_{};
    std::vector<material_sampled_stage> shown_{};
    std::uint64_t turn_{};
    std::size_t largest_{};
    Seen_points seen_{};
    Request request_{};
    id<MTLBuffer> objects_{};
    material_texel mean_{};
};

}
}

struct material_sampler : graphics::materials::Sampler {
    using Sampler::Sampler;
};

namespace graphics::materials {

// --- [EDITING]

auto Sampler::edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure> {
    const bool surrounded = around.has_value();
    release();
    recorder->storing.outcome = {};
    const auto kept = change(std::move(stated), owner, std::move(around));
    const bool holds = !surrounded && kept.closes && kept.surveys == itself(kept.earlier.size());
    relief_.plan(surveys, kept.surveys);
    coarsest_ = holds ? coarsest_ : 0.0F;
    std::ranges::for_each(std::views::indices(holds ? 0 : 1), [this](int) { overviews_.clear(); });
    describe();
    return recorder->storing.outcome;
}

// --- [STAGES]

auto Sampler::describe() -> void {
    const auto& nodes = stages.program->surfaces.nodes;
    const auto prepared = [](std::size_t node, float pitch) static {
        const bool found = pitch < INFINITY;
        return material_sampled_stage{.node = static_cast<std::uint32_t>(node), .preparation = found ? material_preparation_prepared : material_preparation_omitted, .pitch = found ? pitch : 0.0F};
    };
    const auto guided = [&](std::size_t node) {
        constexpr auto widest = 2048.0F;
        return prepared(node, std::max(domain.bounds.placement.texel, simd_reduce_max(domain.size()) / widest));
    };
    const auto pitch_of = [&](std::size_t survey) {
        const auto pitches = std::views::values(overviews_) | std::views::transform([&](const Overview_maps& maps) { return survey < maps.held.size() && maps.held[survey] ? maps.pitch : INFINITY; });
        return overviews_.empty() ? 0.0F : std::ranges::max(pitches);
    };
    shown_.clear();
    std::ranges::for_each(std::views::indices(nodes.size()), [&](std::size_t node) {
        const auto exposure = surveys.sites[node + 1U].input;
        const bool looks = exposure && surveys.crosses(surveys.held[*exposure]);
        const auto definition = library().catalog->record(nodes[node].stage);
        const bool follows = !domain.spatial && definition && holds_guide(*definition);
        shown_.append_range(std::array{looks ? std::optional{prepared(node, pitch_of(*exposure))} : std::nullopt, follows ? std::optional{guided(node)} : std::nullopt} | std::views::join);
    });
    std::ranges::for_each(std::views::enumerate(surveys.held), [&](const auto& entry) {
        const auto& [index, survey] = entry;
        shown_.insert(shown_.end(), survey.external && surveys.crosses(survey) ? 1U : 0U, prepared(nodes.size(), pitch_of(static_cast<std::size_t>(index))));
    });
}

// --- [PLANNING]

auto Sampler::accepted(const material_points& points, std::span<const material_plane> planes, const Request& wanted) const -> std::expected<void, Failure> {
    const auto& [places, steps, slots] = wanted.points.textures;
    const auto& output = wanted.output;
    const auto read = [&](id<MTLTexture> _Nullable texture, MTLDataType kind) {
        return library().accepts(texture, MTLTextureUsageShaderRead, kind) && texture.width == places.width && texture.height == places.height;
    };
    const auto numbers = wanted.points.objects | std::views::transform(&material_sampled_object::slot);
    const auto pages = std::uint64_t{relief_.levels.table.count} * wanted.points.objects.size();
    std::vector<id<MTLTexture> _Nullable> outputs{output.rows};
    outputs.append_range(output.planes | std::views::transform(&Plane::texture));
    return scheduling::valid(
        {{.holds = read(places, MTLDataTypeFloat) && places.pixelFormat == MTLPixelFormatRGBA32Float && std::max(places.width, places.height) <= shading_grid_longest_side,
             .reason = "the places of the points are an RGBA32Float texture of up to 16,384 texels a side, readable on this device"},
            {.holds = read(steps, MTLDataTypeFloat) && (steps.pixelFormat == MTLPixelFormatRGBA16Float || steps.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the steps of the points are an RGBA16Float or RGBA32Float texture of the size of the places"},
            {.holds = slots == nil || (read(slots, MTLDataTypeUInt) && slots.pixelFormat == MTLPixelFormatR32Uint),
                .reason = "the slots of the points are an R32Uint texture of the size of the places"},
            {.holds = std::isfinite(points.spacing) && points.spacing >= 0.0F, .reason = "the spacing of the points is a finite count of pixels"},
            {.holds = std::ranges::adjacent_find(numbers) == numbers.end(), .reason = "two objects of the points name the same slot"},
            {.holds = pages < std::numeric_limits<std::uint32_t>::max(), .reason = "the domain is too long at this pitch for as many objects"},
            {.holds = std::ranges::all_of(planes, std::bind_front(states_lanes, std::cref(library()))),
                .reason = "a plane needs a texture and up to four lanes its properties have, each with a finite range"},
            {.holds = output.rows != nil || !planes.empty() || output.ranged || wanted.averages, .reason = "the points are formed into a plane, rows, a measure or a mean"},
            {.holds = std::ranges::all_of(output.planes, [&](const Plane& plane) { return plane.writable(library(), wanted.points.extent()); })
                      && (output.rows == nil || (output.rows.width == places.width && output.rows.height == places.height)),
                .reason = "every plane and the rows need a writable texture on this device at the size of the points"},
            {.holds = library().rows(output.rows, output.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, inputs(), stages.program->images, wanted.points.textures), .reason = "a plane overlaps another, the points or a material input"}});
}

auto Sampler::fitting_slots() const -> std::optional<std::size_t> {
    const auto columns = std::size_t{relief_.levels.table.columns};
    const auto each = relief_.slot_bytes();
    const auto tile = static_cast<double>(stages.tile_texels()) * static_cast<double>(stages.tile_bytes() + sizeof(material_texel) + sizeof(material_point));
    const auto room = static_cast<std::size_t>(std::max(budget_ - tile - beside(), 0.0)) / std::max(each, 1UZ);
    const auto highest = std::size_t{shading_grid_longest_side} / material_page_slot * columns;
    const auto slots = each > 0U ? std::min({pieces(relief_.levels.table.count * known_.size(), columns) * columns, room / columns * columns, highest}) : 0UZ;
    return slots != relief_.count() ? std::optional{slots} : std::nullopt;
}

auto Sampler::begin(const Request& wanted) -> std::expected<void, Failure> {
    const auto& points = wanted.points;
    const auto extent = points.extent();
    entries_.clear();
    entries_.reserve(points.objects.size());
    std::ranges::for_each(points.objects, [this](const material_sampled_object& row) {
        const Host_object object{.object = row.object, .instance = row.instance, .face = row.face};
        const auto held = static_cast<std::uint32_t>(std::ranges::find(known_, object) - known_.begin());
        known_.insert(known_.end(), held == known_.size() ? 1U : 0U, object);
        entries_.push_back(held);
    });
    std::erase_if(overviews_, [this](const auto& entry) { return !std::ranges::contains(entries_, entry.first); });
    stages.identifying = wanted.identifying;
    std::ranges::for_each(surveys.ask(wanted.output.measures()), [this](Relief_survey& survey) {
        survey.forget();
        stages.drop(survey.source);
        relief_.plan(surveys, itself(surveys.held.size()));
    });
    largest_ = std::max(largest_, extent.width * extent.height);
    delivery.fit(tile_share * budget_, closing_parts, wanted.output.read());
    std::ranges::for_each(fitting_slots(), [this](std::size_t slots) { relief_.reserve(slots); });
    seen_ = std::move(seen_).updated(points, extent);
    objects_ = recorder->storing.copy(points.objects);
    delivery.begin(wanted.output);
    recorder->restart(opening_tasks());
    request_ = wanted;
    return relief_.slot_bytes() > 0U && relief_.count() < entries_.size()
               ? failure(Cause::out_of_memory, std::format("{} surfaces need relief of their own and the sampler may hold {:.0f} MB", entries_.size(), budget_ / 0x1p20))
               : recorder->storing.outcome;
}

auto Sampler::undone(const Failure& cause) -> std::expected<void, Failure> {
    cause.cause == Cause::cancelled ? stages.revert() : forget();
    return std::unexpected{cause};
}

auto Sampler::advance(Progress progress) -> std::expected<void, Failure> {
    const auto again = [&](std::uint32_t named) {
        std::ranges::for_each(std::views::indices(coarsen() ? 0 : 1), [&](int) { stand(named, {.pitch = INFINITY}); });
        recorder->restart(opening_tasks());
        return advance(progress);
    };
    return run(progress).or_else([&](const Failure& cause) { return cause.cause == Cause::out_of_memory && looking_ ? again(*looking_) : undone(cause); });
}

auto Sampler::write(const material_points& points, std::span<const material_plane> planes, const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure> {
    const bool continues = !recorder->tasks.empty() && wanted == request_;
    const auto beginning = [&] { return contain([&] { return begin(wanted); }).or_else(std::bind_front(&Sampler::undone, this)); };
    const auto begun = continues ? std::expected<void, Failure>{} : accepted(points, planes, wanted).and_then(beginning);
    const auto refused = [this](const Failure& cause) -> std::expected<void, Failure> {
        release();
        return std::unexpected{cause};
    };
    const auto finished = [&] {
        stages.finish_keeping();
        describe();
        release();
        return Found_values{.measure = delivery.measured(), .mean = mean_};
    };
    return begun.and_then([&] { return advance(progress); }).or_else(refused).transform([&] { return recorder->tasks.empty() ? std::optional{finished()} : std::nullopt; });
}

// --- [READING]

auto Sampler::opening_tasks() -> std::vector<Task> {
    looking_.reset();
    auto made = laying_tasks();
    made.insert(made.end(),
        seen_.gathered ? 0U : 1U,
        Task{.run = [this] { read_points(); }, .undone = [this] { seen_.gathered.reset(); }, .work = static_cast<double>(2U * seen_.extent.width * seen_.extent.height)});
    made.push_back({.run = [this] { recorder->add(planned_tasks()); }, .work = work_over(static_cast<double>(largest_), count()), .expands = true});
    return made;
}

auto Sampler::read_points() -> void {
    const auto named = static_cast<std::uint32_t>(entries_.size());
    const auto pass = [&](const char* kernel, id<MTLBuffer> counts, id<MTLBuffer> into, const material_pages& table) {
        const material_sampling_batch batch{.first = 0U, .count = 0U, .objects = named, .spacing = seen_.stated.spacing};
        recorder->enqueue(
            {.kernel = {.name = kernel},
                .grid = seen_.extent,
                .textures = {std::from_range, seen_.stated.textures},
                .arguments = {
                    {.slot = 0U, .value = bytes(batch)},
                    {.slot = 1U, .value = Range{.buffer = objects_}},
                    {.slot = 2U, .value = Range{.buffer = counts}},
                    {.slot = 3U, .value = Range{.buffer = into}},
                    {.slot = material_pages_buffer, .value = bytes(table)}
                }});
    };
    const id<MTLBuffer> counts = recorder->storing.copy(std::vector<std::uint32_t>(closing_runs * entries_.size()));
    const id<MTLBuffer> noted = recorder->storing.copy(std::vector<std::uint32_t>(material_page_keys));
    auto unbiased = relief_.levels.table;
    unbiased.bias = Page_levels::usual_bias;
    pass("material_points_counted", counts, noted, unbiased);
    const auto found = recorder->landed<std::uint32_t>(counts);
    auto keys = recorder->landed<std::uint32_t>(noted) | std::views::filter([](std::uint32_t key) static { return key != 0U; }) | std::ranges::to<std::set>();
    auto runs = std::ranges::fold_left(std::views::enumerate(found | std::views::take(closing_runs * named)), std::vector<Run>{}, [=](std::vector<Run> held, const auto& entry) {
        const auto index = static_cast<std::uint32_t>(std::get<0>(entry));
        held.push_back({.object = index % named, .closing = index / named, .first = after(held), .count = std::get<1>(entry)});
        return held;
    });
    auto pages = keys | std::views::transform([this](std::uint32_t key) {
        auto page = relief_.levels.page_of(key);
        page.object = entries_[page.object];
        return page;
    }) | std::ranges::to<std::vector>();
    const id<MTLBuffer> targets = recorder->storing.room<std::uint32_t>(after(runs));
    pass("material_points_gathered", recorder->storing.copy(runs | std::views::transform(&Run::first) | std::ranges::to<std::vector>()), targets, relief_.levels.table);
    seen_.gathered.emplace(std::move(runs), std::move(pages), targets);
}

// --- [PREPARING]

auto Sampler::planned_tasks() -> std::vector<Task> {
    const auto& gathered = *seen_.gathered;
    relief_.choose(relief_.count() == 0U ? std::span<const Page>{} : std::span<const Page>{gathered.pages}, entries_, ++turn_);
    const auto shown = gathered.runs | std::views::filter([](const Run& run) static { return run.count > 0U; }) | std::views::transform(&Run::object) | std::ranges::to<std::set<std::uint32_t>>();
    const auto unseen = [this](std::uint32_t object) { return !overviews_.contains(entries_[object]) && (crosses() || seams.pitch() < INFINITY); };
    auto made = shown | std::views::filter(unseen) | std::views::transform([this](std::uint32_t object) {
        return Task{.run = [this, object] { recorder->add(overview_tasks(object)); }, .work = work_over(overview().all().texels(), count()), .expands = true};
    }) | std::ranges::to<std::vector>();
    made.push_back({.run = [this] { recorder->add(forming_tasks()); }, .work = work_over(static_cast<double>(after(gathered.runs)), count()), .expands = true});
    return made;
}

auto Sampler::forming_tasks() -> std::vector<Task> {
    std::vector<Task> made{};
    std::ranges::for_each(std::views::indices(surveys.held.size()), [&](std::size_t index) { made.append_range(page_tasks(index)); });
    made.append_range(point_tasks());
    return made;
}

auto Sampler::overview() const -> Domain {
    constexpr auto surveyed_bytes = 64.0;
    const auto storm = surveys.pitch();
    const bool carries = storm <= 0.0F || std::ranges::any_of(surveys.held, [this](const Relief_survey& survey) { return surveys.crosses(survey) && !surveys.requests_of(survey).weathering; });
    const auto fitting = static_cast<float>(std::sqrt(domain.all().texels() * surveyed_bytes / overview_room())) * domain.bounds.placement.texel;
    const auto wanted = std::max(carries ? 0.0F : storm, fitting);
    return domain.at_pitch(std::max({crosses() ? wanted : seams.pitch(), domain.bounds.placement.texel, coarsest_}));
}

auto Sampler::coarsen() -> bool {
    constexpr auto least_side = std::int64_t{32};
    const auto over = overview();
    const bool coarser = std::min(over.extent.x, over.extent.y) >= 2 * least_side;
    coarsest_ = coarser ? 2.0F * over.bounds.placement.texel : coarsest_;
    return coarser;
}

auto Sampler::stand(std::uint32_t named, Overview_maps found) -> void {
    const auto before = std::exchange(stood_[named], found.pitch);
    std::ranges::for_each(std::views::indices(std::is_eq(before <=> found.pitch) ? 0 : 1), [&](int) {
        relief_.drop(named);
        stages.drop(0U);
    });
    overviews_[named] = std::move(found);
    looking_.reset();
}

auto Sampler::overview_tasks(std::uint32_t entry) -> std::vector<Task> {
    const auto named = entries_[entry];
    const auto look = [&] {
        auto over = overview();
        over.owner = known_[named];
        auto around = environment;
        around.raised = risen();
        around.borrows = true;
        return std::make_shared<Bake>(recorder, stages.program, over, std::move(around), overview_room(), crosses());
    };
    looking_ = named;
    recorder->wait();
    stages.scratched.clear();
    const auto bake = data::outcomes::iterate(look(), [&](const std::shared_ptr<Bake>& held) { return !held->fitted() && coarsen() ? std::optional{look()} : std::nullopt; });
    const auto adopt = [this, named, bake] {
        const auto shared =
            std::views::zip_transform([this](const Relief_survey& own, const Relief_survey& found) { return surveys.crosses(own) ? found.around : std::nullopt; }, surveys.held, bake->surveys.held);
        recorder->wait();
        recorder->storing.outcome =
            recorder->storing.outcome.transform([&] { stand(named, {.pitch = bake->domain.bounds.placement.texel, .held = shared | std::ranges::to<std::vector>(), .cuts = bake->seams.cuts}); });
        bake->rest();
    };
    const auto looking = [&] {
        auto made = bake->preparing_tasks();
        std::ranges::for_each(
            std::views::indices(surveys.held.size()) | std::views::filter([&](std::size_t index) { return surveys.crosses(surveys.held[index]) && !bake->surveys.whole(bake->surveys.held[index]); }),
            [&](std::size_t index) { made.append_range(bake->survey_tasks(index, bake->domain.all())); });
        made.push_back({.run = adopt});
        return made;
    };
    const auto omitted = [&] {
        stand(named, {.pitch = INFINITY});
        return std::vector<Task>{};
    };
    const auto cost = bake->cost();
    return cost.bytes <= cost.allowed ? looking() : omitted();
}

auto Sampler::page_tasks(std::size_t index) -> std::vector<Task> {
    const auto source = surveys.held[index].source;
    const auto& maps = relief_.surveys[index].maps;
    std::vector<Task> made{};
    const auto run_of = [this](const Page& page) { return std::pair{relief_.levels.closing(page), static_cast<std::uint32_t>(std::ranges::find(entries_, page.object) - entries_.begin())}; };
    const auto listed = [&](std::vector<Run> held, const Page& page) {
        const auto [closing, object] = run_of(page);
        const Run next{.object = object, .closing = closing, .first = after(held), .count = page_texels};
        return merged(std::move(held), next);
    };
    const auto pending = [&](std::size_t map) {
        auto pages = relief_.unprepared(maps[map]);
        return pages.empty() ? std::nullopt : std::optional{std::pair{map, std::move(pages)}};
    };
    std::ranges::for_each(std::views::indices(maps.size()) | std::views::transform(pending) | std::views::join, [&](auto& entry) {
        auto& [map, pages] = entry;
        std::ranges::stable_sort(pages, {}, run_of);
        const id<MTLBuffer> records = relief_.records(pages, entries_);
        const auto runs = map == 0U ? std::ranges::fold_left(pages, std::vector<Run>{}, listed) : std::vector<Run>{};
        made.append_range(batches_of(runs, stages.side) | std::views::transform([&](const Batch& batch) {
            const auto raise = [this, index, source, records, batch] {
                const auto tile = laid(records, batch, index);
                const id<MTLBuffer> state = seams.form(tile, source);
                recorder->enqueue(tile.placed(Recorder::pass({.name = "material_pages_raised"}, tile, {relief_.surveys[index].maps.front().texture}, {{3U, state}}, domain.region(tile, stages.side))));
            };
            return Task{.run = raise, .work = work_over(batch.run.count, source)};
        }));
        const auto count = map != 0U ? std::optional{pages.size()} : std::nullopt;
        made.push_back(
            {.run = [this, index, map, records, count] { std::ranges::for_each(count, [&](std::size_t held) { relief_.measure(index, map, records, held); }); },
                .settled = [this, index, map, kept = std::move(pages)] { relief_.mark(relief_.surveys[index].maps[map], kept); },
                .work = static_cast<double>(count.value_or(0UZ) * page_texels)});
    });
    return made;
}

// --- [FORMING]

auto Sampler::surround(std::uint32_t entry) -> void {
    const auto overview = overviews_.find(entries_[entry]);
    const bool looked = overview != overviews_.end();
    seams.cuts = looked ? overview->second.cuts : std::array<Tile_seam, 2U>{};
    std::ranges::for_each(std::views::zip(surveys.held, relief_.surveys, std::views::iota(0UZ)), [&](auto row) {
        auto& [survey, pages, index] = row;
        const auto finest = surveys.requests_of(survey).finest;
        auto around = looked && index < overview->second.held.size() ? overview->second.held[index].value_or(Exposure_maps{}) : Exposure_maps{};
        around.unworn = around.unworn != nil || around.ground == nil ? around.unworn : around.heights;
        around.sky = pages.sky != 0U ? pages.maps[pages.sky].texture : nil;
        around.heights = finest > 0.0F ? pages.maps.front().texture : nil;
        around.finest = finest;
        const auto maps = std::array{around.sky, around.ground, around.runoff, around.regions, around.heights, around.washed, around.soil};
        survey.around = std::ranges::any_of(maps, [](id<MTLTexture> _Nullable map) static { return map != nil; }) ? std::optional{around} : std::nullopt;
        survey.covered = survey.mapped = domain.all();
        std::ranges::for_each(std::views::zip(survey.fields, pages.fields), [&](auto field) { std::get<0>(field).map = pages.maps[std::get<1>(field)].texture; });
    });
}

auto Sampler::laid(id<MTLBuffer> listed, const Batch& batch, std::optional<std::size_t> raised) -> Tile {
    const auto& [textures, objects, spacing, contents, depths] = seen_.stated;
    const material_sampling_batch settings{.first = batch.run.first, .count = batch.run.count, .objects = static_cast<std::uint32_t>(objects.size()), .spacing = spacing};
    Point_list points{.arguments = relief_.arguments(raised ? 0.0F : relief_.levels.table.bias), .closing = batch.run.closing};
    points.arguments.push_back({.slot = material_points_buffer, .value = Range{.buffer = stages.scratch_buffer("points", sizeof(material_point) * stages.tile_texels())}});
    auto listing = Recorder::pass({.name = raised ? "material_pages_listed" : "material_points_listed"},
        batch.tile,
        raised ? std::vector<id<MTLTexture> _Nullable>{} : std::vector<id<MTLTexture> _Nullable>(std::from_range, textures),
        {{1U, listed}, {3U, objects_}},
        domain.region(batch.tile, stages.side));
    listing.textures.insert(listing.textures.end(), raised ? 0U : 1U, depths);
    listing.arguments.push_back({.slot = 0U, .value = bytes(settings)});
    listing.arguments.append_range(points.arguments);
    recorder->enqueue(listing);
    surround(batch.run.object);
    std::ranges::for_each(raised, [this](std::size_t index) { surveys.held[index].forget(); });
    auto tile = batch.tile;
    tile.points = std::make_shared<const Point_list>(std::move(points));
    return tile;
}

auto Sampler::point_tasks() -> std::vector<Task> {
    const auto& gathered = *seen_.gathered;
    const auto points = after(gathered.runs);
    const auto runs = std::ranges::fold_left(gathered.runs, std::vector<Run>{}, [this](std::vector<Run> held, const Run& run) { return merged(std::move(held), run); });
    const auto batches = batches_of(runs, stages.side);
    const auto held = static_cast<double>(relief_.count() * relief_.slot_bytes()) + beside();
    const auto contents = seen_.stated.contents;
    const auto formed = batches
                        | std::views::transform([](const Batch& batch) static { return std::views::repeat(batch.tile, 1U << static_cast<unsigned>(std::popcount(batch.run.closing))); })
                        | std::views::join
                        | std::ranges::to<std::vector>();
    stages.keep({.first = {.x = std::bit_cast<std::int64_t>(contents), .y = std::bit_cast<std::int32_t>(seen_.stated.spacing)}, .size = {.x = points, .y = 1}},
        1U,
        formed,
        contents != 0U ? (1.0 - tile_share) * budget_ - held : 0.0);
    const auto grouped = std::ranges::fold_left(batches, 0UZ, [](std::size_t sum, const Batch& batch) static { return sum + pieces(batch.run.count, material_points_together); });
    const id<MTLBuffer> _Nullable means = request_.averages && points > 0U ? recorder->storing.room<material_texel>(grouped, MTLResourceStorageModeShared) : nil;
    std::size_t groups{};
    std::vector<Task> made{};
    made.reserve(batches.size() + 1U);
    std::ranges::for_each(batches, [&](const Batch& batch) {
        const auto first = static_cast<std::uint32_t>(std::exchange(groups, groups + pieces(batch.run.count, material_points_together)));
        const auto form = [this, batch, means, first, targets = gathered.targets] {
            const auto tile = laid(targets, batch);
            stages.keeping = true;
            const id<MTLBuffer> state = seams.form(tile, count());
            stages.keeping = false;
            delivery.write(request_.output, state, tile);
            std::ranges::for_each(filled(means), [&](id<MTLBuffer> into) { join(into, state, 3U, {.first = first, .count = batch.run.count}, tile); });
        };
        made.push_back({.run = form, .settled = [this] { stages.settle(); }, .work = work_over(batch.run.count, count())});
    });
    made.push_back({.run = [this, means, grouped, points] { mean_ = filled(means).transform([&](id<MTLBuffer> joined) { return averaged(joined, grouped, points); }).value_or(material_texel{}); }});
    return made;
}

auto Sampler::join(id<MTLBuffer> into, id<MTLBuffer> from, std::size_t slot, material_sampling_batch settings, const Tile& tile) -> void {
    recorder->enqueue(tile.placed(
        {.kernel = {.name = "material_joined"},
            .grid = MTLSizeMake(pieces(settings.count, material_points_together), 1U, 1U),
            .arguments = {{.slot = 0U, .value = bytes(settings)}, {.slot = 1U, .value = Range{.buffer = into}}, {.slot = slot, .value = Range{.buffer = from}}},
            .weight = material_points_together}));
}

auto Sampler::averaged(id<MTLBuffer> joined, std::size_t groups, std::size_t points) -> material_texel {
    const auto [whole, _] = data::outcomes::iterate(std::pair{joined, groups}, [this](const std::pair<id<MTLBuffer>, std::size_t>& held) {
        const auto& [texels, count] = held;
        const auto reduced = [&, left = pieces(count, material_points_together)] {
            const id<MTLBuffer> into = recorder->storing.room<material_texel>(left, MTLResourceStorageModeShared);
            join(into, texels, 4U, {.count = static_cast<std::uint32_t>(count)}, {});
            return std::pair{into, left};
        };
        return count > 1U ? std::optional{reduced()} : std::nullopt;
    });
    const auto found = recorder->landed<material_texel>(whole);
    auto mean = found.empty() ? material_texel{} : found.front();
    mean.coverage /= static_cast<float>(points);
    return mean;
}

// --- [SURFACES]

auto open_sampler(const Sampled_surface& surface, std::uint64_t memory, scheduling_pace pace)
    -> std::expected<std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>, Failure> {
    auto plain = surface;
    plain.domain.padding = 0U;
    std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>> sampler{new material_sampler{plain, static_cast<double>(memory > 0U ? memory : usual_memory), pace}};
    const auto outcome = sampler->recorder->storing.outcome;
    return outcome.transform([&] { return std::move(sampler); });
}

auto edit_sampler(material_sampler& sampler, const Sampled_surface& surface, bool surrounded) -> std::expected<void, Failure> {
    return sampler.edit(surface.program, surface.owner, surrounded ? std::optional{surface.environment} : std::nullopt);
}

auto form_rows(material_sampler& sampler, const material_points& points, id<MTLTexture> _Nullable depths, id<MTLTexture> rows, std::uint64_t row_mask, Progress progress)
    -> std::expected<void, Failure> {
    return sampler.write(points, {}, {.points = points_of(points, sampler.domain.owner, depths), .output = {.rows = rows, .row_mask = row_mask}}, progress).transform([](const auto&) static {});
}

// --- [INTERFACE]

extern "C" auto material_sampler_create(material_program* program,
    const material_instance* _Nullable instance,
    const material_domain* domain,
    const material_environment* _Nullable environment,
    uint64_t memory,
    scheduling_pace pace,
    material_sampler* _Nullable* _Nonnull sampler,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto around = environment != nullptr ? *environment : material_environment{};
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, *domain, around)
            .and_then([&] { return instanced(program->state, numbers); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return open_sampler({.program = std::move(stated), .owner = owner_of(numbers), .domain = *domain, .environment = Environment{around}}, memory, pace);
            })
            .transform([&](auto made) { *sampler = made.release(); });
    }));
}

extern "C" auto material_sampler_edit(
    material_sampler* sampler, material_program* program, const material_instance* _Nullable instance, const material_environment* _Nullable environment, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto around = data::outcomes::borrowed(environment);
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, sampler->domain.bounds, around.value_or(material_environment{}))
            .and_then([&] { return instanced(program->state, numbers); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return sampler->edit(std::move(stated), owner_of(numbers), around.transform([](const material_environment& next) static { return Environment{next}; }));
            });
    }));
}

extern "C" auto material_sampler_write(material_sampler* sampler,
    const material_points* points,
    const material_plane* _Nullable planes,
    size_t plane_count,
    METAL_OBJECT(MTLTexture) _Nullable rows,
    uint64_t row_mask,
    uint32_t parts,
    const uint32_t* _Nullable cancelled,
    double* _Nullable share,
    material_measure* _Nullable measure,
    material_texel* _Nullable mean,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const auto stated = data::outcomes::borrowed(planes, plane_count);
        Request wanted{
            .points = points_of(*points, sampler->domain.owner),
            .output = Output::over(*sampler->stages.program->library, {.planes = planes, .plane_count = plane_count, .rows = rows, .row_mask = row_mask}),
            .averages = mean != nullptr,
        };
        wanted.output.ranged = measure != nullptr;
        wanted.identifying =
            wanted.averages || wanted.output.ranged || (row_mask & material_property_rows(material_property_stage)) != 0U
            || std::ranges::any_of(wanted.output.planes, [](const auto& plane) static { return std::ranges::contains(plane.channels(), material_property_stage, &material_delivery_lane::property); });
        return sampler->write(*points, stated, wanted, {.parts = parts, .cancelled = cancelled, .share = share}).transform([&](const std::optional<Found_values>& found) {
            std::ranges::for_each(found, [&](const Found_values& values) {
                std::ranges::for_each(data::outcomes::borrowed(measure), [&](material_measure& into) { into = values.measure; });
                std::ranges::for_each(data::outcomes::borrowed(mean), [&](material_texel& into) { into = values.mean; });
            });
        });
    }));
}

extern "C" auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        constexpr auto side = 512UZ;
        const auto& library = *program->state->library;
        const auto size = MTLSizeMake(std::clamp(count, 1UZ, side), std::clamp(pieces(count, side), 1UZ, side), 1U);
        Storing storing{.memory = library.queue->memory()};
        const auto image = [&] { return storing.kept([&] { return texture(storing.memory, {.format = MTLPixelFormatRGBA32Float, .extent = size}, MTLResourceStorageModeShared); }); };
        const std::array planes{image(), image(), image()};
        const auto& [places, steps, output] = planes;
        const auto sampled = [&](const auto& sampler) {
            const auto asked = data::outcomes::borrowed(points, count);
            void* const destination = values;
            const auto result = data::outcomes::borrowed(static_cast<std::byte*>(destination), count * sizeof(packed_float4));
            const material_plane plane{.texture = static_cast<decltype(material_plane::texture)>(output), .lanes = {{.property = property}}};
            const material_points seen{.places = static_cast<decltype(material_points::places)>(places), .steps = static_cast<decltype(material_points::steps)>(steps)};
            const Request wanted{.points = points_of(seen, {}), .output = Output::over(library, {.planes = &plane, .plane_count = 1U}), .identifying = property == material_property_stage};
            std::vector<simd_float4> held(size.width * size.height, simd_float4{footprint, 0.0F, 0.0F, footprint});
            fill(steps, std::as_bytes(std::span{held}));
            return data::outcomes::each(std::views::indices(pieces(count, held.size())), [&](std::size_t index) {
                const auto first = index * held.size();
                const auto given = asked.subspan(first, std::min(held.size(), count - first));
                std::ranges::fill(held, simd_float4{});
                std::ranges::transform(given, held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                fill(places, std::as_bytes(std::span{held}));
                return sampler->write(seen, std::span{&plane, 1UZ}, wanted, {}).transform([&](const auto&) {
                    read(output, std::as_writable_bytes(std::span{held}));
                    std::ranges::copy(std::as_bytes(std::span{held}.first(given.size())), result.subspan(first * sizeof(packed_float4)).begin());
                });
            });
        };
        const auto opened = [&] {
            const auto texels = static_cast<std::uint32_t>(std::clamp(std::ceil(program->state->width() / footprint), 1.0F, 0x1p31F));
            const material_domain domain{.placement = {.texel = footprint}, .width = texels, .height = texels, .across = shading_texture_wrap_clamp, .down = shading_texture_wrap_clamp};
            return validate_sampling(*program->state, domain, {}).and_then([&] {
                return open_sampler({.program = program->state, .domain = domain, .environment = Environment{material_environment{}}, .spatial = true}, 0U, scheduling_pace_shared);
            });
        };
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
                                                                  : storing.outcome.and_then(opened).and_then(sampled);
    }));
}

extern "C" auto material_sampler_stages_read(const material_sampler* sampler, const material_sampled_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    const auto held = sampler->stages_read();
    *stages = held.data();
    return held.size();
}

extern "C" auto material_sampler_destroy(material_sampler* _Nullable sampler) noexcept -> void { std::default_delete<material_sampler>{}(sampler); }

}

#pragma clang assume_nonnull end
