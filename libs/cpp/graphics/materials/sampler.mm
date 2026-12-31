#include "sampler.hxx"

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/materials/sampling/pages.hxx"
#include "graphics/scheduling/objects.hxx"
#include "graphics/scheduling/transients.hxx"
#include "records.hxx"

#pragma clang assume_nonnull begin

using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Range;
using graphics::scheduling::Storing;

namespace graphics::materials {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto tile_share = 0.375;
constexpr auto overview_share = 0.25;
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

    Texels extent{.x = static_cast<std::int64_t>(textures.front().width), .y = static_cast<std::int64_t>(textures.front().height)};
    bool slotted{textures.back() != nil};
    bool spatial{depths != nil};

    auto alike(const Points& other) const -> bool {
        return contents == other.contents && extent == other.extent && slotted == other.slotted && spatial == other.spatial && std::is_eq(spacing <=> other.spacing)
               && std::ranges::equal(std::as_bytes(std::span{objects}), std::as_bytes(std::span{other.objects}));
    }

    auto operator==(const Points& other) const -> bool { return textures == other.textures && depths == other.depths && alike(other); }
};

struct Request {
    Points points{};
    Output output{};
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

struct Gathered_points {
    std::vector<Run> runs;
    std::vector<Page> pages;
    id<MTLBuffer> objects;
    id<MTLBuffer> targets;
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

auto sampled_owner(const material_sampled_object& row) -> Host_object { return {.object = row.object, .instance = row.instance, .face = row.face}; }

auto points_of(const material_points& stated, Host_object owner, id<MTLTexture> _Nullable depths = nil) -> Points {
    const auto count = stated.slots == nullptr ? std::min(stated.object_count, 1UZ) : stated.object_count;
    auto objects = data::outcomes::borrowed(stated.objects, count) | std::ranges::to<std::vector>();
    const bool named = !objects.empty() && stated.slots != nullptr;
    objects.resize(named ? objects.size() : 1U, material_sampled_object{.slot = 0U, .object = owner.object, .instance = owner.instance, .face = owner.face});
    std::ranges::sort(objects, {}, &material_sampled_object::slot);
    return {
        .textures = {id<MTLTexture>{stated.places}, id<MTLTexture>{stated.steps}, named ? id<MTLTexture>{stated.slots} : nil},
        .objects = std::move(objects),
        .spacing = std::is_eq(stated.spacing <=> 0.0F) ? 1.0F : stated.spacing,
        .contents = stated.contents,
        .depths = depths
    };
}

auto pieces(std::size_t count, std::size_t each) -> std::size_t { return count / each + static_cast<std::size_t>(count % each != 0U); }

auto after(const std::vector<Run>& runs) -> std::uint32_t { return runs.empty() ? 0U : runs.back().end(); }

auto batches_of(std::ranges::bidirectional_range auto&& runs, std::uint32_t side, bool crosses) -> std::vector<Batch> {
    const auto together = [=](const Run& left, const Run& right) { return left.closing == right.closing && (left.object == right.object || (left.closing == 0U && !crosses)); };
    std::vector<Batch> made{};
    std::ranges::for_each(runs | std::views::chunk_by(together), [&](const auto& group) {
        const auto run = group.front();
        const auto count = group.back().end() - run.first;
        const auto rows = run.closing != 0U ? side / closing_runs : side;
        const auto complete = count / side;
        const auto parts = (complete + rows - 1U) / rows + static_cast<std::uint32_t>(count % side != 0U);
        std::ranges::for_each(std::views::indices(parts), [&](std::uint32_t part) {
            const auto offset = std::min(part * rows, complete) * side;
            const auto width = std::min(count - offset, side);
            const auto height = std::clamp((count - offset) / side, 1U, rows);
            const auto index = static_cast<std::uint32_t>(made.size());
            made.push_back(
                {.run = {.object = run.object, .closing = run.closing, .first = run.first + offset, .count = width * height},
                    .tile = {.first = {.x = index % tile_columns * side, .y = index / tile_columns * side}, .width = width, .height = height}});
        });
    });
    return made;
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
    Sampler(Recorder& into [[clang::lifetimebound]], const Sampled_surface& surface, double bytes)
        : Formation{into, surface.program, {.bounds = surface.domain, .owner = surface.owner, .spatial = surface.spatial}, surface.environment}, relief_{into, surface.domain}, budget_{bytes} {
        stages.parts = closing_runs;
        relief_.levels.table.closing = {seams.strip(0U), seams.strip(1U)};
        relief_.plan(surveys);
        describe();
    }

    auto edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure>;

    auto write(const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure>;

    auto stages_read() const [[clang::lifetimebound]] -> std::span<const material_sampled_stage> { return shown_; }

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

    // --- [PLANNING]

    auto describe() -> void;
    auto accepted(const Request& wanted) const -> std::expected<void, Failure>;
    auto fitting_slots() const -> std::optional<std::size_t>;
    auto begin(const Request& wanted) -> std::expected<void, Failure>;
    auto advance(Progress progress) -> std::expected<void, Failure>;
    auto undone(const Failure& cause) -> std::expected<void, Failure>;

    // --- [TASKS]

    MEANING("All of a call: what lies under the surface, its points, then what they need") auto opening_tasks() -> std::vector<Task>;
    auto read_points() -> void;
    MEANING("The looks no earlier call made, one after another, then the pages and points that stand on them") auto planned_tasks(const Gathered_points& gathered) -> std::vector<Task>;
    auto overview_tasks(std::uint32_t named) -> std::vector<Task>;
    auto forming_tasks(const Gathered_points& gathered) -> std::vector<Task>;
    auto page_tasks(const Gathered_points& gathered, std::size_t index) -> std::vector<Task>;
    auto point_tasks(const Gathered_points& gathered) -> std::vector<Task>;

    MEANING("Adds the tasks the points of this call need, once they are read") auto add(auto tasks) -> void {
        std::ranges::for_each(gathered_, [&](const Gathered_points& gathered) { recorder.add(std::invoke(tasks, this, gathered)); });
    }

    // --- [FORMING]

    auto overview_room() const -> double { return budget_ * (crosses() ? overview_share / static_cast<double>(positions_.size()) : tile_share); }

    auto overview() const -> Domain;
    MEANING("Looks at half as many texels a side from now on, where that still tells something") auto coarsen() -> bool;
    MEANING("Ends a look. Pages that stood on one at another pitch are prepared anew") auto stand(std::uint32_t named, Overview_maps found) -> void;
    auto surround(std::uint32_t entry) -> void;
    auto laid(id<MTLBuffer> listed, id<MTLBuffer> objects, const Batch& batch, std::optional<std::size_t> raised = std::nullopt) -> Tile;
    auto join(id<MTLBuffer> into, id<MTLBuffer> from, material_sampling_batch settings, const Tile& tile = {}) -> void;
    auto averaged(id<MTLBuffer> joined, std::size_t groups, std::size_t points) -> material_texel;

    auto forget() -> void {
        stages.forget();
        delivery.forget();
        relief_.forget();
        overviews_.clear();
        gathered_.reset();
        recorder.storing().outcome = {};
    }

    auto release() -> void {
        recorder.restart();
        request_.output = {};
        request_.points.textures = {};
        request_.points.depths = nil;
    }

    auto retain_points(bool compatible) -> void { gathered_ = compatible ? std::exchange(gathered_, std::nullopt) : std::nullopt; }

    Relief_pages relief_;
    double budget_;
    std::map<Host_object, std::uint32_t> known_{};
    std::map<std::uint32_t, std::uint32_t> positions_{};
    std::vector<std::uint32_t> entries_{};
    std::map<std::uint32_t, Overview_maps> overviews_{};
    std::map<std::uint32_t, float> stood_ MEANING("Pitch of the look the pages of an object stand on"){};
    std::optional<std::uint32_t> looking_ MEANING("Object looked at now"){};
    float coarsest_{};
    std::vector<material_sampled_stage> shown_{};
    std::uint64_t turn_{};
    std::size_t largest_{};
    std::optional<Gathered_points> gathered_{};
    Request request_{};
    material_texel mean_{};
};

}
}

struct material_sampler {
    graphics::materials::Recorder recorder;
    graphics::materials::Sampler work;

    material_sampler(const graphics::materials::Sampled_surface& surface, double bytes, scheduling_pace pace)
        : recorder{surface.program->library->queue, pace}, work{recorder, surface, bytes} {}
};

namespace graphics::materials {

// --- [EDITING]

auto Sampler::edit(std::shared_ptr<const Program> stated, Host_object owner, std::optional<Environment> around) -> std::expected<void, Failure> {
    const bool surrounded = around.has_value();
    release();
    retain_points(stages.program->library == stated->library);
    recorder.storing().outcome = {};
    const auto kept = change(std::move(stated), owner, std::move(around));
    const bool holds = !surrounded && kept.closes && std::ranges::equal(kept.surveys, std::views::indices(kept.earlier.size()), std::equal_to{});
    relief_.plan(surveys, kept.surveys);
    coarsest_ = holds ? coarsest_ : 0.0F;
    overviews_.erase(holds ? overviews_.end() : overviews_.begin(), overviews_.end());
    describe();
    return recorder.storing().outcome;
}

// --- [STAGES]

auto Sampler::describe() -> void {
    const auto& nodes = stages.program->surfaces.nodes;
    const auto prepared = [](std::size_t node, float pitch) static {
        const bool found = pitch < INFINITY;
        return material_sampled_stage{.node = static_cast<std::uint32_t>(node), .preparation = found ? material_preparation_prepared : material_preparation_omitted, .pitch = found ? pitch : 0.0F};
    };
    const auto guided = [&](std::size_t node) { return prepared(node, std::max(domain.bounds.placement.texel, simd_reduce_max(domain.size()) / Evaluations::longest_plane)); };
    const auto pitch_of = [&](std::size_t survey) {
        const auto pitches = std::views::values(overviews_) | std::views::transform([&](const Overview_maps& maps) { return survey < maps.held.size() && maps.held[survey] ? maps.pitch : INFINITY; });
        return overviews_.empty() ? 0.0F : std::ranges::max(pitches);
    };
    shown_.clear();
    std::ranges::for_each(std::views::indices(nodes.size()), [&](std::size_t node) {
        const auto exposure = surveys.sites[node + 1U].input;
        const bool looks = exposure && surveys.crosses(surveys.held[*exposure]);
        const bool follows = !domain.spatial && holds_guide(nodes[node].stage());
        shown_.append_range(std::array{looks ? std::optional{prepared(node, pitch_of(*exposure))} : std::nullopt, follows ? std::optional{guided(node)} : std::nullopt} | std::views::join);
    });
    std::ranges::for_each(std::views::enumerate(surveys.held), [&](const auto& entry) {
        const auto& [index, survey] = entry;
        shown_.insert(shown_.end(), survey.external && surveys.crosses(survey) ? 1U : 0U, prepared(nodes.size(), pitch_of(static_cast<std::size_t>(index))));
    });
}

// --- [PLANNING]

auto Sampler::accepted(const Request& wanted) const -> std::expected<void, Failure> {
    const auto& [places, steps, slots] = wanted.points.textures;
    const auto& output = wanted.output;
    const auto read = [&](id<MTLTexture> _Nullable texture, MTLDataType kind) {
        return accepts(library(), texture, MTLTextureUsageShaderRead, kind) && texture.width == places.width && texture.height == places.height;
    };
    const auto numbers = wanted.points.objects | std::views::transform(&material_sampled_object::slot);
    const auto pages = std::uint64_t{relief_.levels.table.count} * wanted.points.objects.size();
    return scheduling::valid(
        {{.holds = read(places, MTLDataTypeFloat) && places.pixelFormat == MTLPixelFormatRGBA32Float && std::max(places.width, places.height) <= shading_grid_longest_side,
             .reason = "the places of the points are an RGBA32Float texture of up to 16,384 texels a side, readable on this device"},
            {.holds = read(steps, MTLDataTypeFloat) && (steps.pixelFormat == MTLPixelFormatRGBA16Float || steps.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the steps of the points are an RGBA16Float or RGBA32Float texture of the size of the places"},
            {.holds = slots == nil || (read(slots, MTLDataTypeUInt) && slots.pixelFormat == MTLPixelFormatR32Uint),
                .reason = "the slots of the points are an R32Uint texture of the size of the places"},
            {.holds = std::isfinite(wanted.points.spacing) && wanted.points.spacing > 0.0F, .reason = "the spacing of the points is a finite count of pixels"},
            {.holds = std::ranges::adjacent_find(numbers) == numbers.end(), .reason = "two objects of the points name the same slot"},
            {.holds = pages < std::numeric_limits<std::uint32_t>::max(), .reason = "the domain is too long at this pitch for as many objects"},
            {.holds = output.rows != nil || !output.planes.empty() || output.ranged || wanted.averages, .reason = "the points are formed into a plane, rows, a measure or a mean"},
            {.holds = output.writable(library(), wanted.points.extent.grid()), .reason = "every plane and the rows need a writable texture on this device at the size of the points"},
            {.holds = accepts_rows(library(), output.rows, output.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(output.textures(), inputs(), stages.program->images, wanted.points.textures), .reason = "a plane overlaps another, the points or a material input"}});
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
    const auto extent = points.extent.grid();
    entries_.clear();
    positions_.clear();
    entries_.reserve(points.objects.size());
    std::ranges::for_each(points.objects, [this](const material_sampled_object& row) {
        const auto named = known_.try_emplace(sampled_owner(row), static_cast<std::uint32_t>(known_.size())).first->second;
        positions_.try_emplace(named, static_cast<std::uint32_t>(entries_.size()));
        entries_.push_back(named);
    });
    std::erase_if(overviews_, [this](const auto& entry) { return !positions_.contains(entry.first); });
    const bool summed = wanted.averages || wanted.output.ranged;
    const bool textured = domain.bounds.placement.texel > 0.0F;
    stages.identifying = summed || (wanted.output.row_mask & material_property_rows(material_property_stage)) != 0U || std::ranges::any_of(wanted.output.planes, [](const Plane& plane) static {
        return std::ranges::contains(plane.channels(), material_property_stage, &material_delivery_lane::property);
    });
    request(!textured ? Wanted_measures{} : summed ? Wanted_measures{.sky = true, .shape = true} : wanted.output.measures(), [this](const Surveys& changed) { relief_.plan(changed); });
    largest_ = std::max(largest_, extent.width * extent.height);
    delivery.fit(tile_share * budget_, stages.parts, wanted.output.read());
    std::ranges::for_each(fitting_slots(), [this](std::size_t slots) { relief_.reserve(slots); });
    retain_points(points.contents != 0U && request_.points.alike(points));
    delivery.begin(wanted.output);
    request_ = wanted;
    recorder.restart(opening_tasks());
    return (stages.side < stages.parts && seams.pitch() < INFINITY) || (relief_.slot_bytes() > 0U && relief_.count() < positions_.size())
               ? failure(Cause::out_of_memory, std::format("{} surfaces need relief of their own and the sampler may hold {:.0f} MB", positions_.size(), budget_ / 0x1p20))
               : recorder.storing().outcome;
}

auto Sampler::undone(const Failure& cause) -> std::expected<void, Failure> {
    cause.cause == Cause::cancelled ? stages.revert() : forget();
    return std::unexpected{cause};
}

auto Sampler::advance(Progress progress) -> std::expected<void, Failure> {
    const auto again = [&](std::uint32_t named) {
        std::ranges::for_each(std::views::indices(coarsen() ? 0 : 1), [&](int) { stand(named, {.pitch = INFINITY}); });
        recorder.restart(opening_tasks());
        return advance(progress);
    };
    return run(progress).or_else([&](const Failure& cause) { return cause.cause == Cause::out_of_memory && looking_ ? again(*looking_) : undone(cause); });
}

auto Sampler::write(const Request& wanted, Progress progress) -> std::expected<std::optional<Found_values>, Failure> {
    const bool continues = !recorder.finished() && wanted == request_;
    const auto beginning = [&] { return contain([&] { return begin(wanted); }).or_else(std::bind_front(&Sampler::undone, this)); };
    const auto begun = continues ? std::expected<void, Failure>{} : accepted(wanted).and_then(beginning);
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
    return begun.and_then([&] { return advance(progress); }).or_else(refused).transform([&] { return recorder.finished() ? std::optional{finished()} : std::nullopt; });
}

// --- [READING]

auto Sampler::opening_tasks() -> std::vector<Task> {
    looking_.reset();
    auto made = laying_tasks();
    made.insert(made.end(), gathered_ ? 0U : 1U, Task{.run = [this] { read_points(); }, .undone = [this] { gathered_.reset(); }, .work = 2.0 * Window{.size = request_.points.extent}.texels()});
    made.push_back({.run = [this] { add(&Sampler::planned_tasks); }, .work = work_over(static_cast<double>(largest_), count()), .expands = true});
    return made;
}

auto Sampler::read_points() -> void {
    const auto& points = request_.points;
    const id<MTLBuffer> objects = recorder.storing().copy(points.objects);
    const auto named = static_cast<std::uint32_t>(entries_.size());
    const material_sampling_batch batch{.objects = named, .spacing = points.spacing};
    const auto pass = [&](const char* kernel, Range runs, id<MTLBuffer> into, const material_pages& table) {
        recorder.enqueue(
            {.kernel = {.name = kernel},
                .grid = points.extent.grid(),
                .textures = {std::from_range, points.textures},
                .arguments = {
                    {.slot = 0U, .value = bytes(batch)},
                    {.slot = 1U, .value = Range{.buffer = objects}},
                    {.slot = 2U, .value = std::move(runs)},
                    {.slot = 3U, .value = Range{.buffer = into}},
                    {.slot = material_pages_buffer, .value = bytes(table)}
                }});
    };
    const auto bins = closing_runs * entries_.size();
    const id<MTLBuffer> noted = recorder.storing().copy(std::vector<std::uint32_t>(material_page_keys + bins));
    auto unbiased = relief_.levels.table;
    unbiased.bias = Page_levels::usual_bias;
    pass("material_points_counted", {.buffer = noted, .offset = material_page_keys * sizeof(std::uint32_t)}, noted, unbiased);
    const auto found = recorder.landed<std::uint32_t>(noted);
    const auto counts = found | std::views::drop(material_page_keys) | std::views::take(bins);
    std::vector<std::uint32_t> starts(counts.size());
    std::exclusive_scan(counts.begin(), counts.end(), starts.begin(), 0U);
    auto runs = std::views::indices(static_cast<std::uint32_t>(counts.size()))
                | std::views::filter([&](std::uint32_t index) { return counts[index] != 0U; })
                | std::views::transform([&](std::uint32_t index) { return Run{.object = index % named, .closing = index / named, .first = starts[index], .count = counts[index]}; })
                | std::ranges::to<std::vector>();
    const auto keys = found | std::views::take(material_page_keys) | std::views::filter([](std::uint32_t key) static { return key != 0U; }) | std::ranges::to<std::flat_set<std::uint32_t>>();
    auto pages = keys | std::views::transform([this](std::uint32_t key) {
        auto page = relief_.levels.page_of(key);
        page.object = entries_[page.object];
        return page;
    }) | std::ranges::to<std::vector>();
    pages.append_range(runs | std::views::take(relief_.levels.table.texel > 0.0F ? std::ssize(runs) : 0) | std::views::transform([this](const Run& run) {
        return Page{.object = entries_[run.object], .level = relief_.levels.table.levels - 1U};
    }));
    const id<MTLBuffer> targets = recorder.storing().room<std::uint32_t>(after(runs));
    pass("material_points_gathered", {.buffer = recorder.storing().copy(starts)}, targets, relief_.levels.table);
    std::ranges::for_each(stages.cuts, [](Surface_cut& cut) static { cut.tiles.clear(); });
    gathered_.emplace(std::move(runs), std::move(pages), objects, targets);
}

// --- [PREPARING]

auto Sampler::planned_tasks(const Gathered_points& gathered) -> std::vector<Task> {
    relief_.choose(relief_.count() == 0U ? std::span<const Page>{} : std::span<const Page>{gathered.pages}, entries_, ++turn_);
    const bool surveys_needed = crosses() || seams.pitch() < INFINITY;
    const auto owner = [this](const Run& run) { return entries_[run.object]; };
    const auto unseen = [this](std::uint32_t named) { return !overviews_.contains(named); };
    const auto shown =
        std::span{gathered.runs}.first(surveys_needed ? gathered.runs.size() : 0UZ) | std::views::transform(owner) | std::views::filter(unseen) | std::ranges::to<std::flat_set<std::uint32_t>>();
    const auto work = shown.empty() ? 0.0 : work_over(overview().all().texels(), count());
    auto made = shown
                | std::views::transform([this, work](std::uint32_t named) { return Task{.run = [this, named] { recorder.add(overview_tasks(named)); }, .work = work, .expands = true}; })
                | std::ranges::to<std::vector>();
    made.push_back({.run = [this] { add(&Sampler::forming_tasks); }, .work = work_over(static_cast<double>(after(gathered.runs)), count()), .expands = true});
    return made;
}

auto Sampler::forming_tasks(const Gathered_points& gathered) -> std::vector<Task> {
    std::vector<Task> made{};
    std::ranges::for_each(std::views::indices(surveys.held.size()), [&](std::size_t index) { made.append_range(page_tasks(gathered, index)); });
    made.append_range(point_tasks(gathered));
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

auto Sampler::overview_tasks(std::uint32_t named) -> std::vector<Task> {
    const auto look = [&] {
        auto over = overview();
        over.owner = sampled_owner(request_.points.objects[*data::outcomes::find(positions_, named)]);
        auto around = environment;
        around.raised = risen();
        around.borrows = true;
        return std::make_shared<Bake>(recorder, stages.program, over, std::move(around), overview_room(), crosses());
    };
    looking_ = named;
    recorder.wait();
    stages.scratch = {};
    const auto bake = data::outcomes::iterate(look(), [&](const std::shared_ptr<Bake>& held) { return !held->fitted() && coarsen() ? std::optional{look()} : std::nullopt; });
    const auto adopt = [this, named, bake] {
        const auto shared =
            std::views::zip_transform([this](const Relief_survey& own, const Relief_survey& found) { return surveys.crosses(own) ? found.around : std::nullopt; }, surveys.held, bake->surveys.held);
        recorder.wait();
        recorder.storing().outcome =
            recorder.storing().outcome.transform([&] { stand(named, {.pitch = bake->domain.bounds.placement.texel, .held = shared | std::ranges::to<std::vector>(), .cuts = bake->seams.cuts}); });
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

auto Sampler::page_tasks(const Gathered_points& gathered, std::size_t index) -> std::vector<Task> {
    const auto source = surveys.held[index].source;
    const auto& maps = relief_.surveys[index].maps;
    std::vector<Task> made{};
    const auto run_of = [this](const Page& page) { return std::pair{relief_.levels.closing(page), *data::outcomes::find(positions_, page.object)}; };
    const auto pending = [&](std::size_t map) {
        auto pages = relief_.unprepared(maps[map]);
        return pages.empty() ? std::nullopt : std::optional{std::pair{map, std::move(pages)}};
    };
    std::ranges::for_each(std::views::indices(maps.size()) | std::views::transform(pending) | std::views::join, [&](auto& entry) {
        auto& [map, pages] = entry;
        std::ranges::stable_sort(pages, {}, run_of);
        const id<MTLBuffer> records = relief_.records(pages, positions_);
        const auto runs = std::views::indices(map == 0U ? static_cast<std::uint32_t>(pages.size()) : 0U) | std::views::transform([&](std::uint32_t at) {
            const auto [closing, object] = run_of(pages[at]);
            return Run{.object = object, .closing = closing, .first = at * page_texels, .count = page_texels};
        });
        made.append_range(batches_of(runs, stages.side, crosses()) | std::views::transform([&](const Batch& batch) {
            const auto raise = [this, index, source, records, batch, objects = gathered.objects] {
                const auto tile = laid(records, objects, batch, index);
                const id<MTLBuffer> _Nullable state = seams.form(tile, source);
                recorder.enqueue(tile.placed(Recorder::pass({.name = "material_pages_raised"}, tile, {relief_.surveys[index].maps.front().texture}, {{3U, state}}, domain.region(tile, stages.side))));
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
        const bool worn = around.unworn == nil && around.ground != nil;
        const id<MTLTexture> _Nullable unworn = worn ? around.heights : around.unworn;
        around.unworn = unworn;
        around.sky = pages.sky != 0U ? pages.maps[pages.sky].texture : nil;
        around.heights = finest > 0.0F ? pages.maps.front().texture : nil;
        around.finest = finest;
        const auto maps = std::array{around.sky, around.ground, around.runoff, around.regions, around.heights, around.washed, around.soil};
        survey.around = std::ranges::any_of(maps, [](id<MTLTexture> _Nullable map) static { return map != nil; }) ? std::optional{around} : std::nullopt;
        survey.covered = survey.mapped = domain.all();
        std::ranges::for_each(std::views::zip(survey.fields, pages.fields), [&](auto field) { std::get<0>(field).map = pages.maps[std::get<1>(field)].texture; });
    });
}

auto Sampler::laid(id<MTLBuffer> listed, id<MTLBuffer> objects, const Batch& batch, std::optional<std::size_t> raised) -> Tile {
    const auto& source = request_.points;
    const material_sampling_batch settings{.first = batch.run.first, .count = batch.run.count, .objects = static_cast<std::uint32_t>(source.objects.size()), .spacing = source.spacing};
    Point_list points{.arguments = relief_.arguments(raised ? 0.0F : relief_.levels.table.bias), .closing = batch.run.closing};
    const auto scratch = stages.scratch_buffer(stages.scratch.points, sizeof(material_point) * stages.tile_texels());
    std::ranges::for_each(filled(scratch), [&](id<MTLBuffer> buffer) { points.arguments.push_back({.slot = material_points_buffer, .value = Range{.buffer = buffer}}); });
    auto listing = Recorder::pass({.name = raised ? "material_pages_listed" : "material_points_listed"},
        batch.tile,
        raised ? std::vector<id<MTLTexture> _Nullable>{} : std::vector<id<MTLTexture> _Nullable>(std::from_range, source.textures),
        {{1U, listed}, {3U, objects}},
        domain.region(batch.tile, stages.side));
    listing.textures.insert(listing.textures.end(), raised ? 0U : 1U, source.depths);
    listing.arguments.push_back({.slot = 0U, .value = bytes(settings)});
    listing.arguments.append_range(points.arguments);
    recorder.enqueue(std::move(listing));
    surround(batch.run.object);
    std::ranges::for_each(raised, [this](std::size_t index) { surveys.held[index].forget(); });
    auto tile = batch.tile;
    tile.points = std::make_shared<const Point_list>(std::move(points));
    return tile;
}

auto Sampler::point_tasks(const Gathered_points& gathered) -> std::vector<Task> {
    const auto points = after(gathered.runs);
    const auto batches = batches_of(gathered.runs, stages.side, crosses());
    const auto held = static_cast<double>(relief_.count() * relief_.slot_bytes()) + beside();
    const auto tiles = batches | std::views::transform([](const Batch& batch) static { return Cut_place::part(batch.tile, 1U << static_cast<unsigned>(std::popcount(batch.run.closing))); });
    stages.keep({.source = {.size = request_.points.extent}, .tiles = {std::from_range, tiles}}, request_.points.contents != 0U ? (1.0 - tile_share) * budget_ - held : 0.0);
    const auto grouped = std::ranges::fold_left(batches, 0UZ, [](std::size_t sum, const Batch& batch) static { return sum + pieces(batch.run.count, material_points_together); });
    const id<MTLBuffer> _Nullable means = request_.averages && points > 0U ? recorder.storing().room<material_texel>(grouped, MTLResourceStorageModeShared) : nil;
    std::size_t groups{};
    std::vector<Task> made{};
    made.reserve(batches.size() + 1U);
    std::ranges::for_each(batches, [&](const Batch& batch) {
        const auto first = static_cast<std::uint32_t>(std::exchange(groups, groups + pieces(batch.run.count, material_points_together)));
        const auto form = [this, batch, means, first, targets = gathered.targets, objects = gathered.objects] {
            const auto tile = laid(targets, objects, batch);
            std::ranges::for_each(filled(seams.form(tile)), [&](id<MTLBuffer> state) {
                delivery.write(request_.output, state, tile);
                std::ranges::for_each(filled(means), [&](id<MTLBuffer> into) { join(into, state, {.first = first, .count = batch.run.count}, tile); });
            });
        };
        made.push_back({.run = form, .settled = [this] { stages.settle(); }, .work = work_over(batch.run.count, count())});
    });
    made.push_back({.run = [this, means, grouped, points] { mean_ = filled(means).transform([&](id<MTLBuffer> joined) { return averaged(joined, grouped, points); }).value_or(material_texel{}); }});
    return made;
}

auto Sampler::join(id<MTLBuffer> into, id<MTLBuffer> from, material_sampling_batch settings, const Tile& tile) -> void {
    recorder.enqueue(tile.placed(
        {.kernel = {.name = "material_joined"},
            .grid = {.width = pieces(settings.count, material_points_together), .height = 1U, .depth = 1U},
            .arguments = {{.slot = 0U, .value = bytes(settings)}, {.slot = 1U, .value = Range{.buffer = into}}, {.slot = tile.points ? 3U : 4U, .value = Range{.buffer = from}}},
            .weight = material_points_together}));
}

auto Sampler::averaged(id<MTLBuffer> joined, std::size_t groups, std::size_t points) -> material_texel {
    const auto [whole, _] = data::outcomes::iterate(std::pair{joined, groups}, [this](const std::pair<id<MTLBuffer>, std::size_t>& held) {
        const auto& [texels, count] = held;
        const auto reduced = [&, left = pieces(count, material_points_together)] {
            const id<MTLBuffer> into = recorder.storing().room<material_texel>(left, MTLResourceStorageModeShared);
            join(into, texels, {.count = static_cast<std::uint32_t>(count)});
            return std::pair{into, left};
        };
        return count > 1U ? std::optional{reduced()} : std::nullopt;
    });
    const auto found = recorder.landed<material_texel>(whole);
    auto mean = found.empty() ? material_texel{} : found.front();
    mean.coverage /= static_cast<float>(points);
    return mean;
}

// --- [SURFACES]

auto open_sampler(const Sampled_surface& surface, std::uint64_t memory, scheduling_pace pace)
    -> std::expected<std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>, Failure> {
    auto plain = surface;
    plain.domain.padding = 0U;
    std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>> sampler{
        new material_sampler{plain, static_cast<double>(memory > 0U ? memory : Sampled_surface::usual_memory), pace}
    };
    return sampler->recorder.storing().outcome.transform([&] { return std::move(sampler); });
}

auto edit_sampler(material_sampler& sampler, const Sampled_surface& surface, bool surrounded) -> std::expected<void, Failure> {
    return sampler.work.edit(surface.program, surface.owner, surrounded ? std::optional{surface.environment} : std::nullopt);
}

auto form_rows(material_sampler& sampler, const material_points& points, id<MTLTexture> _Nullable depths, id<MTLTexture> rows, std::uint64_t row_mask, Progress progress)
    -> std::expected<void, Failure> {
    return sampler.work.write({.points = points_of(points, sampler.work.domain.owner, depths), .output = {.rows = rows, .row_mask = row_mask}}, progress).transform([](const auto&) static {});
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
    return answer(error, [&] {
        const auto around = environment != nullptr ? *environment : material_environment{};
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, *domain, around)
            .and_then([&] { return instanced(program->state, numbers).and_then(&Instanced::made); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return open_sampler({.program = std::move(stated), .owner = owner_of(numbers), .domain = *domain, .environment = Environment{around}}, memory, pace);
            })
            .transform([&](auto made) { *sampler = made.release(); });
    });
}

extern "C" auto material_sampler_edit(
    material_sampler* sampler, material_program* program, const material_instance* _Nullable instance, const material_environment* _Nullable environment, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] {
        const auto around = data::outcomes::borrowed(environment);
        const auto numbers = data::outcomes::borrowed(instance);
        return validate_sampling(*program->state, sampler->work.domain.bounds, around.value_or(material_environment{}))
            .and_then([&] { return instanced(program->state, numbers).and_then(&Instanced::made); })
            .and_then([&](std::shared_ptr<const Program> stated) {
                return sampler->work.edit(std::move(stated), owner_of(numbers), around.transform([](const material_environment& next) static { return Environment{next}; }));
            });
    });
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
    return answer(error, [&] {
        const material_window window{.planes = planes, .plane_count = plane_count, .rows = rows, .row_mask = row_mask};
        return Output::over(*sampler->work.stages.program->library, window)
            .and_then([&](Output output) {
                output.ranged = measure != nullptr;
                return sampler->work.write(
                    {.points = points_of(*points, sampler->work.domain.owner), .output = std::move(output), .averages = mean != nullptr}, {.parts = parts, .cancelled = cancelled, .share = share});
            })
            .transform([&](const std::optional<Found_values>& found) {
                std::ranges::for_each(found, [&](const Found_values& values) {
                    std::ranges::for_each(data::outcomes::borrowed(measure), [&](material_measure& into) { into = values.measure; });
                    std::ranges::for_each(data::outcomes::borrowed(mean), [&](material_texel& into) { into = values.mean; });
                });
            });
    });
}

extern "C" auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] -> std::expected<void, Failure> {
        const auto sample = [&] {
            constexpr auto side = 512UZ;
            const auto& library = *program->state->library;
            const MTLSize size{.width = std::min(count, side), .height = std::min(pieces(count, side), side), .depth = 1U};
            Storing storing{.memory = library.queue->memory()};
            const auto image = [&](MTLTextureUsage usage) { return storing.image({.format = MTLPixelFormatRGBA32Float, .extent = size, .usage = usage}, MTLResourceStorageModeShared); };
            const std::array planes{image(MTLTextureUsageShaderRead), image(MTLTextureUsageShaderRead), image(MTLTextureUsageShaderWrite)};
            const auto& [places, steps, output] = planes;
            const auto sampled = [&](const auto& sampler) {
                const auto asked = data::outcomes::borrowed(points, count);
                const auto result = std::as_writable_bytes(data::outcomes::borrowed(values, count));
                const material_plane plane{.texture = static_cast<decltype(material_plane::texture)>(output), .lanes = {{.property = property}}};
                return Output::over(library, {.planes = &plane, .plane_count = 1U}).and_then([&](Output into) {
                    const Request wanted{.points = {.textures = {places, steps, nil}, .objects = {material_sampled_object{}}, .spacing = 1.0F}, .output = std::move(into)};
                    std::vector<simd_float4> held(size.width * size.height, simd_float4{footprint, 0.0F, 0.0F, footprint});
                    fill(steps, std::as_bytes(std::span{held}));
                    return data::outcomes::each(std::views::indices(pieces(count, held.size())), [&](std::size_t index) {
                        const auto first = index * held.size();
                        const auto given = asked.subspan(first, std::min(held.size(), count - first));
                        const auto written = std::ranges::transform(given, held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                        std::ranges::fill(written.out, held.end(), simd_float4{});
                        fill(places, std::as_bytes(std::span{held}));
                        return sampler->work.write(wanted, {}).transform([&](const auto&) {
                            read(output, std::as_writable_bytes(std::span{held}));
                            std::ranges::copy(std::as_bytes(std::span{held}.first(given.size())), result.subspan(first * sizeof(packed_float4)).begin());
                        });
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
            return storing.outcome.and_then(opened).and_then(sampled);
        };
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
                                                                  : sample();
    });
}

extern "C" auto material_sampler_stages_read(const material_sampler* sampler, const material_sampled_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    const auto held = sampler->work.stages_read();
    *stages = held.data();
    return held.size();
}

extern "C" auto material_sampler_destroy(material_sampler* _Nullable sampler) noexcept -> void { std::default_delete<material_sampler>{}(sampler); }

}

#pragma clang assume_nonnull end
