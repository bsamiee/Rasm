#include <Metal/Metal.h>
#include <objc/objc.h>
#include <objc/runtime.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <mutex>
#include <numeric>
#include <optional>
#include <ranges>
#include <string>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "errors.hxx"
#include "plan.hxx"
#include "queue.h"
#include "queue.hxx"
#include "transients.hxx"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::fold;
using data::outcomes::traverse;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto plan_bytes = 1UZ << 15U;
constexpr auto most_plans = 8UZ;
constexpr MTLTextureUsage every_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsageShaderAtomic;

// --- [TYPES] ---------------------------------------------------------------------------

struct Use {
    std::optional<std::size_t> first{};
    std::size_t last{};
    MTLTextureUsage usage{};
    bool written{};
};

struct Placed {
    id<MTLResource> _Nullable resource{};
    std::size_t offset{};
};

struct Made {
    std::uint32_t role;
    id<MTLResource> resource;
};

struct Section {
    std::reference_wrapper<const Operation> operation;
    std::size_t index;
    std::reference_wrapper<const scheduling_plan> plan;
    std::vector<Use> uses;
    std::vector<Placed> placed;
    std::vector<Step> after{};
    std::size_t first{};
    bool prepares{};
    std::uint64_t kept{};
};

struct Pass_targets {
    std::vector<Access> touched{};

    auto meets(std::span<const Access> later) const -> bool {
        return std::ranges::any_of(
            later, [&](const Access& next) { return std::ranges::any_of(touched, [&](const Access& held) { return (held.written || next.written) && aliases(held.resource, next.resource); }); });
    }
};

struct Prepared {
    std::optional<std::uint64_t> key;
    id<MTLResource> resource;
};

struct Handed {
    std::reference_wrapper<Bound> bound;
    id<MTLResource> _Nullable resource;
};

struct Need {
    scheduling_resource content;
    MTLTextureUsage usage{};
    Lifetime alive;
    std::vector<std::reference_wrapper<Placed>> places{};
    bool filled{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLANS]

auto resources_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_resource> { return borrowed(plan.resources, plan.resource_count); }

auto passes_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_pass> { return borrowed(plan.passes, plan.pass_count); }

auto usage_of(scheduling_access access) -> MTLTextureUsage {
    switch (access) {
    case scheduling_access_read:
        return MTLTextureUsageShaderRead;
    case scheduling_access_written:
        return MTLTextureUsageShaderWrite;
    case scheduling_access_updated:
        return MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic;
    }
    __builtin_verbose_trap("graphics::scheduling", "a plan states an access outside its enumeration");
}

auto touch(const scheduling_pass& pass, std::invocable<std::uint32_t, scheduling_access, MTLTextureUsage> auto visit) -> void {
    const auto target = [&](const scheduling_target& drawn) { std::invoke(visit, drawn.resource, drawn.access, MTLTextureUsageRenderTarget); };
    std::ranges::for_each(
        borrowed(pass.arguments, pass.argument_count), [&](const scheduling_argument& argument) { std::invoke(visit, argument.resource, argument.access, usage_of(argument.access)); });
    std::ranges::for_each(borrowed(pass.draw), [&](const scheduling_draw& draw) {
        std::ranges::for_each(borrowed(draw.targets, draw.target_count), target);
        std::ranges::for_each(borrowed(draw.depth), target);
    });
    std::invoke(visit, pass.counted, scheduling_access_read, MTLTextureUsageUnknown);
}

auto uses_of(const scheduling_plan& plan) -> std::vector<Use> {
    std::vector<Use> uses(plan.resource_count + 1U);
    std::ranges::for_each(std::views::enumerate(passes_of(plan)), [&](const auto& row) {
        const auto& [at, pass] = row;
        const auto index = static_cast<std::size_t>(at);
        touch(pass, [&](std::uint32_t place, scheduling_access access, MTLTextureUsage usage) {
            auto& use = uses[place];
            use = {.first = use.first.value_or(index), .last = index, .usage = use.usage | usage, .written = use.written || access != scheduling_access_read};
        });
    });
    uses.erase(uses.begin());
    return uses;
}

auto in_range(const scheduling_plan& plan) -> bool {
    return std::ranges::all_of(passes_of(plan), [&](const scheduling_pass& pass) {
        bool holds = true;
        touch(pass, [&](std::uint32_t place, scheduling_access, MTLTextureUsage) { holds = holds && place <= plan.resource_count; });
        return holds;
    });
}

auto alike(const scheduling_resource& first, const scheduling_resource& second) -> bool {
    return first.kind == second.kind && (second.format == scheduling_format_any || first.format == second.format) && (second.extent[0] == 0U || std::ranges::equal(first.extent, second.extent))
           && std::max(first.levels, 1U) == std::max(second.levels, 1U) && first.bytes == second.bytes;
}

// --- [CONTENT]

auto shape_of(const scheduling_resource& content, MTLTextureUsage usage) -> Shape {
    const auto& [width, height, depth] = content.extent;
    const bool layered = content.kind == scheduling_resource_kind_planes;
    const bool solid = content.kind == scheduling_resource_kind_volume;
    const bool atomic = content.format == scheduling_format_r32_uint || content.format == scheduling_format_rg32_uint;
    return {
        .format = static_cast<MTLPixelFormat>(content.format),
        .extent = MTLSizeMake(width, height, solid ? depth : 1U),
        .levels = std::max(content.levels, 1U),
        .slices = layered ? depth : 0U,
        .usage = atomic ? usage : usage & ~MTLTextureUsageShaderAtomic,
        .type = solid     ? MTLTextureType3D
                : layered ? MTLTextureType2DArray
                          : MTLTextureType2D
    };
}

auto is_buffer(const scheduling_resource& content) -> bool { return content.kind == scheduling_resource_kind_buffer; }

auto allocated(const Memory& memory, const scheduling_resource& content, MTLTextureUsage usage) -> std::expected<id<MTLResource>, Failure> {
    constexpr auto erased = [](id<MTLResource> made) static { return made; };
    const auto image = [&] {
        return valid({{.holds = content.format != scheduling_format_any, .reason = "a texture the library makes has no format"}}).and_then([&] {
            return texture(memory, shape_of(content, usage | MTLTextureUsageShaderRead)).transform(erased);
        });
    };
    return is_buffer(content) ? buffer(memory, content.bytes).transform(erased) : image();
}

auto fits(id<MTLResource> _Nullable resource, std::size_t offset, const scheduling_resource& content, bool written) -> bool {
    const auto room = [&](id<MTLBuffer> held) { return offset <= held.length && held.length - offset >= content.bytes; };
    const auto pictured = [&](id<MTLTexture> held) {
        const auto stated = shape_of(content, MTLTextureUsageUnknown);
        return held.textureType == stated.type
               && (!written
                   || (held.width == stated.extent.width && held.height == stated.extent.height && held.depth == stated.extent.depth && held.arrayLength == std::max(stated.slices, 1UZ)
                       && held.mipmapLevelCount >= stated.levels));
    };
    return is_buffer(content) ? filled(buffer_of(resource)).transform(room).value_or(false) : filled(texture_of(resource)).transform(pictured).value_or(false);
}

auto part_of(id<MTLTexture> _Nullable whole, const scheduling_argument& argument) -> std::expected<id<MTLTexture> _Nullable, Failure> {
    const auto selected = [&](id<MTLTexture> held) {
        return valid({{.holds = argument.plane == 0U || held.textureType == MTLTextureType2DArray, .reason = "one slice of a volume cannot be bound by itself"},
                         {.holds = argument.level <= held.mipmapLevelCount && argument.plane <= held.arrayLength, .reason = "a pass binds a level or a plane its texture lacks"}})
            .and_then([&] { return required<id<MTLTexture>>(view_of(held, argument.level, argument.plane), "no view of a texture"); });
    };
    const auto parted = argument.level != 0U || argument.plane != 0U ? filled(whole) : std::nullopt;
    return parted.transform(selected).value_or(std::expected<id<MTLTexture> _Nullable, Failure>{whole});
}

auto place_of(const Section& section, std::uint32_t place) -> Placed { return place != 0U ? section.placed[place - 1U] : Placed{}; }

auto concrete(scheduling_resource content, const Bound& given, const scheduling_request& request) -> scheduling_resource {
    const auto picture = texture_of(given.resource);
    const auto stored = buffer_of(given.resource);
    const auto kept = [](auto stated, std::unsigned_integral auto held, auto other) { return stated != 0U ? stated : held != 0U ? static_cast<decltype(stated)>(held) : other; };
    content.format = static_cast<scheduling_format>(kept(std::to_underlying(content.format), std::to_underlying(picture.pixelFormat), std::to_underlying(given.format)));
    content.format = content.format != scheduling_format_any ? content.format : scheduling_format_rgba16_float;
    content.extent[0] = kept(content.extent[0], picture.width, request.width);
    content.extent[1] = kept(content.extent[1], picture.height, request.height);
    content.extent[2] = kept(content.extent[2], std::max(picture.depth, picture.arrayLength), 1U);
    content.bytes = std::max<std::uint64_t>({content.bytes, stored.length, sizeof(simd_uint4)});
    return content;
}

// --- [ARGUMENTS]

auto kernel_of(const Section& section, const scheduling_pass& stated) -> Kernel {
    constexpr auto listed = [](const char* const* _Nullable names, std::size_t count) static {
        return borrowed(names, count) | std::views::transform([](const char* name) static { return std::string{name}; }) | std::ranges::to<std::vector>();
    };
    constexpr auto constants = [](const auto& row) static {
        return borrowed(row.constants, row.constant_count) | std::views::transform([](const scheduling_constant& constant) static {
            const auto bits = constant.type == scheduling_constant_type_bool ? std::uint32_t{constant.value != 0U} : constant.value;
            return Constant{.index = constant.index, .value = bits, .type = constant.type};
        });
    };
    const auto function = [&](const scheduling_function& step) {
        std::map<std::uint32_t, Constant> values{};
        std::ranges::for_each(constants(step), [&](Constant constant) { values.insert_or_assign(constant.index, constant); });
        return Function{.name = step.name, .constants = values | std::views::values | std::ranges::to<std::vector>()};
    };
    return {
        .name = stated.function,
        .constants = constants(stated) | std::ranges::to<std::vector>(),
        .reachable = listed(stated.linked, stated.linked_count),
        .chain = borrowed(stated.chain).transform([&](const scheduling_chain& chain) {
            return Chain{
                .name = chain.name,
                .steps = borrowed(chain.steps, chain.step_count) | std::views::transform(function) | std::ranges::to<std::vector>(),
                .advance = spelled(chain.advance),
                .inputs = chain.inputs
            };
        }),
        .library = section.operation.get().library
    };
}

auto size_of(std::span<const std::uint32_t, 3> sides) -> MTLSize { return MTLSizeMake(sides[0], sides[1], sides[2]); }

auto bound_at(const Section& section, const scheduling_pass& stated, scheduling_stage stage) -> std::expected<Pass, Failure> {
    auto arguments = borrowed(stated.arguments, stated.argument_count) | std::views::filter([stage](const scheduling_argument& argument) { return argument.stage == stage; });
    auto records = arguments | std::views::filter([](const scheduling_argument& argument) static {
        return argument.kind == scheduling_argument_kind_record;
    }) | std::views::transform([](const scheduling_argument& argument) static {
        return std::pair{argument.slot, borrowed(static_cast<const std::byte*>(argument.bytes), argument.size) | std::ranges::to<std::vector>()};
    }) | std::ranges::to<std::map>();
    Pass pass{.kernel = {}};
    const auto picture = [&](const scheduling_argument& argument) { return part_of(static_cast<id<MTLTexture>>(place_of(section, argument.resource).resource), argument); };
    const auto image = [&](const scheduling_argument& argument) {
        return picture(argument).transform([&](id<MTLTexture> _Nullable part) {
            pass.textures.resize(std::max(pass.textures.size(), argument.slot + 1UZ));
            pass.textures[argument.slot] = part;
        });
    };
    const auto range = [&](const scheduling_argument& argument) -> std::expected<void, Failure> {
        const auto [resource, offset] = place_of(section, argument.resource);
        std::ranges::for_each(filled(static_cast<id<MTLBuffer>>(resource)),
            [&](id<MTLBuffer> held) { pass.arguments.push_back({.slot = argument.slot, .value = Range{.buffer = held, .offset = offset + argument.offset}}); });
        return {};
    };
    const auto handle = [&](const scheduling_argument& argument) {
        const auto record = records.find(argument.slot);
        const bool holds = record != records.end() && argument.offset <= record->second.size() && record->second.size() - argument.offset >= sizeof(MTLResourceID);
        return valid({{.holds = holds, .reason = "a handle lies outside the record at its slot"}}).and_then([&] { return picture(argument); }).transform([&](id<MTLTexture> _Nullable part) {
            const auto named = part != nil ? part.gpuResourceID : MTLResourceID{};
            std::ranges::copy(std::as_bytes(std::span{&named, 1UZ}), record->second.begin() + static_cast<std::ptrdiff_t>(argument.offset));
            std::ranges::for_each(filled(part), [&](id<MTLTexture> held) { (argument.access == scheduling_access_read ? pass.reached : pass.written).push_back(held); });
        });
    };
    const auto bind = [&](const scheduling_argument& argument) -> std::expected<void, Failure> {
        switch (argument.kind) {
        case scheduling_argument_kind_texture:
            return image(argument);
        case scheduling_argument_kind_buffer:
            return range(argument);
        case scheduling_argument_kind_record:
            return {};
        case scheduling_argument_kind_handle:
            return handle(argument);
        case scheduling_argument_kind_memory:
            pass.memory.push_back({.slot = argument.slot, .bytes = argument.size});
            return {};
        }
        return failure(Cause::invalid, "a pass binds an argument outside its enumeration");
    };
    return each(arguments, bind).transform([&] {
        pass.arguments.append_range(records | std::views::transform([](auto& row) static { return Argument{.slot = row.first, .value = std::move(row.second)}; }));
        return std::move(pass);
    });
}

// --- [FAILURES]

auto detailed(Failure failure, std::string key, std::uint64_t place) -> Failure {
    failure.details.emplace_back(std::move(key), static_cast<double>(place));
    return failure;
}

// --- [PLANNING]

auto ask(const Operation& operation, const scheduling_request& request, std::span<std::byte> storage, scheduling_refusal& refusal) -> std::size_t {
    return operation.planner(operation.record, &request, storage.data(), storage.size(), &refusal);
}

auto plan_in(std::span<const std::byte> storage [[clang::lifetimebound]]) -> const scheduling_plan& {
    return *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
}

}

// --- [REFUSALS]

auto refused(const scheduling_refusal& refusal) -> std::unexpected<Failure> {
    const auto& [control, value, least, most, row, _] = refusal;
    const auto stated = [&] {
        const auto place = spelled(control);
        auto reason = failure(Cause::invalid, std::format("{} is {}, outside {} to {}", place, value, least, most)).error();
        reason.place = place;
        reason.details = {
            {.key = SCHEDULING_ERROR_CONTROL_KEY, .value = place},
            {.key = SCHEDULING_ERROR_VALUE_KEY, .value = value},
            {.key = SCHEDULING_ERROR_LEAST_KEY, .value = least},
            {.key = SCHEDULING_ERROR_MOST_KEY, .value = most}
        };
        return std::unexpected{row != 0U ? detailed(std::move(reason), SCHEDULING_ERROR_ROW_KEY, row - 1U) : std::move(reason)};
    };
    return control != nullptr ? stated() : failure(Cause::out_of_memory, "a plan does not fit in memory");
}

// --- [CACHE]

class Queue::Cache {
public:
    Cache(const Memory& memory, std::uint64_t limit)
        : limit_{limit}, registration_{memory, this, [](void* context) static noexcept { static_cast<Cache*>(context)->clear(); }} {}

    auto keeps() const -> bool { return limit_ > 0U; }

    auto storage() -> std::vector<std::byte> {
        const std::unique_lock held{lock_};
        auto taken = plans_.empty() ? std::vector<std::byte>(plan_bytes) : std::move(plans_.back());
        plans_.resize(plans_.size() - (plans_.empty() ? 0U : 1U));
        return taken;
    }

    auto give(std::vector<std::vector<std::byte>> plans) -> void {
        const std::unique_lock held{lock_};
        plans_.append_range(plans | std::views::as_rvalue | std::views::take(most_plans - std::min(most_plans, plans_.size())));
    }

    auto find(std::uint64_t key) -> id<MTLResource> _Nullable {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find(entries_, key, &Entry::key);
        const bool known = found != entries_.end();
        std::ranges::rotate(entries_.begin(), found, known ? std::ranges::next(found) : found);
        return known ? entries_.front().kept.resources.front() : nil;
    }

    auto take(std::uint64_t key) -> std::optional<Transients> {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find(entries_, key, &Entry::key);
        const auto taken = [&] {
            std::optional kept{std::move(found->kept)};
            entries_.erase(found);
            return kept;
        };
        return found != entries_.end() ? taken() : std::nullopt;
    }

    auto keep(std::uint64_t key, Transients made) -> void {
        std::vector<Entry> idle;
        const std::unique_lock held{lock_};
        entries_.insert(entries_.begin(), {.key = key, .kept = std::move(made)});
        std::vector<std::uint64_t> totals(entries_.size());
        std::transform_inclusive_scan(entries_.begin(), entries_.end(), totals.begin(), std::plus{}, [](const Entry& entry) static { return entry.kept.bytes; }, std::uint64_t{});
        const auto count = std::ranges::distance(totals.begin(), std::ranges::upper_bound(totals, limit_));
        idle.append_range(entries_ | std::views::drop(count) | std::views::as_rvalue);
        entries_.resize(static_cast<std::size_t>(count));
    }

private:
    struct Entry {
        std::uint64_t key;
        Transients kept;
    };

    auto clear() noexcept -> void {
        std::vector<Entry> entries;
        std::vector<std::vector<std::byte>> plans;
        const std::unique_lock held{lock_};
        entries.swap(entries_);
        plans.swap(plans_);
    }

    std::uint64_t limit_;
    std::mutex lock_{};
    std::vector<Entry> entries_{};
    std::vector<std::vector<std::byte>> plans_{};
    Memory::Registration registration_;
};

// --- [LOWERING]

class Queue::Lowering {
public:
    Lowering(const Queue& queue, bool ahead, bool lent)
        : memory_{queue.memory()}, cache_{queue.cache_}, ahead_{ahead}, lent_{lent} {}

    Lowering(Lowering&&) = delete;

    ~Lowering() { cache_->give(std::move(plans_)); }

    auto state(const Operation& operation, std::size_t index) -> std::expected<void, Failure> {
        const auto pairs = operation.stream != nullptr ? streams_.try_emplace(operation.stream, operation.stream->pairs_).first->second : std::vector<Stream::Pair>{};
        const auto held = std::ranges::fold_left(pairs, std::uint64_t{}, [](std::uint64_t bits, const Stream::Pair& pair) static { return bits | pair_bit(pair.content); });
        const auto place = [&](std::uint64_t kept) { return planned(operation, pairs, kept).and_then([&](const scheduling_plan& plan) { return placed(operation, index, plan, pairs, {}, kept); }); };
        return (ahead_ && operation.stream != nullptr ? place(0U).and_then([&] { return place(~std::uint64_t{}); }) : place(held)).transform_error([index](Failure failure) {
            return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, index);
        });
    }

    auto share() -> std::expected<void, Failure>;

    auto steps() const -> std::expected<std::vector<Step>, Failure> {
        std::vector<Step> stated = mappings_;
        Pass_targets open{};
        return each(sections_ | std::views::filter([this](const Section& section) { return !ahead_ || section.prepares; }), [&](const Section& section) {
            return entered(section, stated, open);
        }).transform([&] { return std::move(stated); });
    }

    auto timed(const Queue& queue, const Submission& trial = {}) const -> std::expected<double, Failure>;

    auto commit() -> void {
        std::ranges::for_each(streams_, [](auto& row) static { row.first->pairs_ = row.second; });
        std::ranges::for_each(handed_, [](const Handed& made) static { made.bound.get().resource = made.resource; });
    }

    auto retire(bool ended, bool proven) -> void {
        std::ranges::for_each(std::views::repeat(scratch_, ended && !scratch_.resources.empty() ? 1 : 0), [&](const Transients& made) { cache_->keep(scratch_key_, made); });
        scratch_ = {};
        std::ranges::for_each(std::exchange(fresh_, {}) | std::views::filter([proven](const Prepared& made) { return proven && made.key; }),
            [&](const Prepared& made) { cache_->keep(*made.key, {.resources = {made.resource}, .bytes = made.resource.allocatedSize}); });
    }

private:
    auto planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t& kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure>;
    auto placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::optional<Made> made, std::uint64_t kept = 0U)
        -> std::expected<void, Failure>;
    auto supplied(const Operation& operation, const scheduling_resource& content, const Use& use) -> std::expected<Placed, Failure>;
    auto prepared(const Operation& operation, std::size_t index, const scheduling_resource& content) -> std::expected<Placed, Failure>;
    auto advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
        -> std::expected<Placed, Failure>;
    auto serve(Section& section) -> std::expected<void, Failure>;
    auto entered(const Section& section, std::vector<Step>& steps, Pass_targets& open) const -> std::expected<void, Failure>;
    auto step_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Step, Failure>;
    auto pass_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Pass, Failure>;
    auto drawing_of(const Section& section, const scheduling_pass& stated, const scheduling_draw& drawn, Pass pass) const -> std::expected<Step, Failure>;
    auto timed(const Queue& queue, const Submission& trial, const Section& section, std::size_t index) const -> std::expected<double, Failure>;

    auto sparse(const scheduling_resource& content, MTLTextureUsage usage) -> std::expected<id<MTLResource>, Failure> {
        const auto device = memory_.device;
        auto descriptor = describe(shape_of(content, usage | MTLTextureUsageShaderRead), MTLResourceStorageModePrivate);
        constexpr auto page = MTLSparsePageSize16;
        descriptor.placementSparsePageSize = page;
        const auto tile = [device sparseTileSizeWithTextureType:descriptor.textureType pixelFormat:descriptor.pixelFormat sampleCount:1 sparsePageSize:page];
        std::vector<MTL4UpdateSparseTextureMappingOperation> tiles{};
        const auto append = [](void* context, std::size_t x, std::size_t y, std::size_t z, std::size_t width, std::size_t offset) {
            auto& operation = static_cast<decltype(tiles)*>(context)->emplace_back();
            operation.mode = MTLSparseTextureMappingModeMap;
            operation.textureRegion = MTLRegionMake3D(x, y, z, width, 1U, 1U);
            operation.heapOffset = offset;
        };
        const auto boxes = borrowed(content.regions, content.region_count);
        const auto count = scheduling_tiles(&boxes.front(), boxes.size(), tile.width, tile.height, tile.depth, append, &tiles);
        auto pages = [MTLHeapDescriptor new];
        pages.type = MTLHeapTypePlacement;
        pages.storageMode = MTLStorageModePrivate;
        pages.maxCompatiblePlacementSparsePageSize = page;
        pages.size = count * [device sparseTileSizeInBytesForSparsePageSize:page];
        return required([device newTextureWithDescriptor:descriptor], "a placement sparse volume").and_then([&](id<MTLTexture> texture) {
            return memory_.allocate<id<MTLHeap>>(pages.size, [&] { return [device newHeapWithDescriptor:pages]; }).transform([&](id<MTLHeap> heap) -> id<MTLResource> {
                objc_setAssociatedObject(texture, @selector(placementSparsePageSize), heap, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
                mappings_.emplace_back(Mapping{.texture = texture, .heap = heap, .tiles = std::move(tiles)});
                return texture;
            });
        });
    }

    auto lasting(const Operation& operation, const scheduling_resource& content, MTLTextureUsage usage) const -> std::expected<id<MTLResource>, Failure> {
        return operation.allocate ? operation.allocate(content, shape_of(content, usage | MTLTextureUsageShaderRead)) : allocated(memory_, content, usage);
    }

    static auto bound(const Operation& operation, std::uint32_t role) -> std::optional<Bound&> {
        return role < operation.resources.size() ? std::optional<Bound&>{operation.resources[role]} : std::nullopt;
    }

    static auto pair_bit(const scheduling_resource& content) -> std::uint64_t { return std::uint64_t{1} << content.pair; }

    static auto lost(const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs) -> std::uint64_t {
        const auto absent = [&](const scheduling_resource& content) {
            return content.source == scheduling_source_previous && std::ranges::none_of(pairs, [&](const Stream::Pair& pair) {
                return pair.content.pair == content.pair && pair.content.identity == content.identity && alike(pair.content, content);
            });
        };
        return std::ranges::fold_left(resources_of(plan) | std::views::filter(absent) | std::views::transform(pair_bit), std::uint64_t{}, std::bit_or{});
    }

    static auto served(const Operation& operation, const scheduling_plan& plan, const scheduling_resource& content) -> std::optional<Bound&> {
        const bool stated = std::ranges::any_of(resources_of(plan), [&](const scheduling_resource& other) { return other.source == scheduling_source_caller && other.role == content.role; });
        const bool held = includes(operation.request.held, content.role);
        return content.source == scheduling_source_next && !stated && !held ? bound(operation, content.role) : std::nullopt;
    }

    static auto shared(const Section& section, const scheduling_resource& content) -> std::optional<std::uint32_t> {
        const auto given = content.source == scheduling_source_caller ? bound(section.operation, content.role) : served(section.operation, section.plan, content);
        const auto number = given.transform(&Bound::passed).value_or(0U);
        const bool alone = content.source == scheduling_source_scratch || (content.source == scheduling_source_next && section.operation.get().stream == nullptr);
        return alone || number != 0U ? std::optional{number} : std::nullopt;
    }

    Memory memory_;
    std::vector<Step> mappings_{};
    std::shared_ptr<Cache> cache_;
    std::vector<std::vector<std::byte>> plans_{};
    std::vector<Section> sections_{};
    std::map<Stream*, std::vector<Stream::Pair>> streams_{};
    std::map<std::uint32_t, id<MTLResource>> kept_{};
    std::vector<Prepared> fresh_{};
    std::vector<Handed> handed_{};
    Transients scratch_{};
    std::uint64_t scratch_key_{};
    std::size_t passes_{};
    bool ahead_;
    bool lent_;
};

// --- [PLANS]

auto Queue::Lowering::planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t& kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
    const auto known = [&](const scheduling_plan& plan) {
        return valid(
            {{.holds = in_range(plan), .reason = "a pass names a resource its plan lacks"}, {.holds = ahead_ || lost(plan, pairs) == 0U, .reason = "a plan reads a frame its stream does not hold"}})
            .transform([&] { return std::cref(plan); });
    };
    const auto answer = [&](this const auto& self, scheduling_request request, std::vector<std::byte> storage) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
        scheduling_refusal refusal{};
        const auto size = ask(operation, request, storage, refusal);
        const auto resized = [&] {
            storage.resize(size);
            return ask(operation, request, storage, refusal);
        };
        const auto needed = size > storage.size() ? resized() : size;
        const auto stated = [&] {
            const auto changed = ahead_ ? 0U : lost(plan_in(storage), pairs) & request.kept;
            kept = request.kept & ~changed;
            request.kept = kept;
            return changed != 0U ? self(request, std::move(storage)) : known(plan_in(plans_.emplace_back(std::move(storage))));
        };
        return needed == 0U                                                  ? refused(refusal)
               : needed > storage.size() || needed < sizeof(scheduling_plan) ? failure(Cause::invalid, "a planner did not fit its plan in the size it requested")
                                                                             : stated();
    };
    const auto asked = [&] {
        auto request = operation.request;
        request.kept = kept;
        return answer(request, cache_->storage());
    };
    return operation.planner != nullptr ? asked() : known(*static_cast<const scheduling_plan*>(operation.record));
}

auto Queue::Lowering::placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::optional<Made> made, std::uint64_t kept)
    -> std::expected<void, Failure> {
    const auto uses = uses_of(plan);
    const auto resolved = [&](const auto& row) -> std::expected<Placed, Failure> {
        const auto& [content, use] = row;
        const bool blank = ahead_ && !made && content.source != scheduling_source_prepared;
        switch (blank ? scheduling_source_scratch : content.source) {
        case scheduling_source_scratch:
            return !blank && content.region_count != 0U && use.first ? sparse(content, use.usage).transform([](id<MTLResource> resource) static { return Placed{.resource = resource}; })
                                                                     : std::expected<Placed, Failure>{Placed{}};
        case scheduling_source_caller:
            return made && made->role == content.role ? std::expected<Placed, Failure>{Placed{.resource = made->resource}} : supplied(operation, content, use);
        case scheduling_source_prepared:
            return prepared(operation, index, content);
        case scheduling_source_previous: {
            const auto held = std::ranges::find(pairs, content.pair, [](const Stream::Pair& pair) static { return pair.content.pair; });
            return Placed{.resource = held != pairs.end() ? held->held : nil};
        }
        case scheduling_source_next:
            return advanced(operation, plan, pairs, content, use);
        }
        return failure(Cause::invalid, "a plan states a source outside its enumeration");
    };
    return traverse(std::views::zip(resources_of(plan), uses), resolved).and_then([&](std::vector<Placed> places) {
        auto& section = sections_.emplace_back(
            Section{.operation = operation, .index = index, .plan = plan, .uses = uses, .placed = std::move(places), .first = passes_, .prepares = made.has_value(), .kept = kept});
        passes_ += plan.pass_count;
        return serve(section);
    });
}

// --- [RESOURCES]

auto Queue::Lowering::supplied(const Operation& operation, const scheduling_resource& content, const Use& use) -> std::expected<Placed, Failure> {
    const auto given = bound(operation, content.role);
    const auto named = [&](Failure refusal) { return detailed(std::move(refusal), SCHEDULING_ERROR_ROLE_KEY, content.role); };
    const auto held = [&] -> std::expected<Placed, Failure> {
        return valid({{.holds = fits(given->resource, given->offset, content, use.written), .reason = "a resource is of another kind or size than its operation states"}}).transform([&] {
            return Placed{.resource = given->resource, .offset = given->offset};
        });
    };
    const auto made = [&] {
        return lasting(operation, content, use.usage).transform([&](id<MTLResource> resource) {
            handed_.emplace_back(*given, resource);
            return Placed{.resource = resource};
        });
    };
    const auto absent = [&] -> std::expected<Placed, Failure> { return failure(Cause::missing, "an operation lacks a resource it reads or fills"); };
    const bool empty = !given || given->resource == nil;
    const bool idle = !use.first;
    const bool wanted = includes(operation.request.wanted, content.role);
    const bool waits = (given && given->passed != 0U) || (empty && ((idle && !wanted) || (lent_ && use.usage == MTLTextureUsageRenderTarget)));
    return (waits ? std::expected<Placed, Failure>{Placed{}} : !empty ? held() : given && (use.written || idle) ? made() : absent()).transform_error(named);
}

auto Queue::Lowering::prepared(const Operation& operation, std::size_t index, const scheduling_resource& content) -> std::expected<Placed, Failure> {
    const auto stated = borrowed(content.made);
    auto reads = stated.transform([](const scheduling_plan& plan) static { return resources_of(plan); }).value_or(std::span<const scheduling_resource>{})
                 | std::views::filter([&](const scheduling_resource& read) { return read.source == scheduling_source_caller && read.role != content.role; })
                 | std::views::transform([&](const scheduling_resource& read) { return bound(operation, read.role).value_or(Bound{}); })
                 | std::ranges::to<std::vector>();
    const bool present = std::ranges::all_of(reads, [](const Bound& read) static { return read.resource != nil; });
    const bool dated = std::ranges::all_of(reads, [](const Bound& read) static { return read.version != 0U; });
    const auto key = std::ranges::fold_left(reads, Digest{}.add(content.identity), [](Digest held, const Bound& read) static { return held.add(read.version); }).value();
    const auto earlier = std::ranges::find(fresh_, std::optional{key}, &Prepared::key);
    const id<MTLResource> found = !dated ? nil : earlier != fresh_.end() ? earlier->resource : cache_->find(key);
    const auto make = [&] {
        return allocated(memory_, content, every_usage).and_then([&](id<MTLResource> resource) {
            return placed(operation, index, *stated, {}, Made{.role = content.role, .resource = resource}).transform([&] {
                fresh_.push_back({.key = dated ? std::optional{key} : std::nullopt, .resource = resource});
                return Placed{.resource = resource};
            });
        });
    };
    const auto later = [&] { return placed(operation, index, *stated, {}, std::nullopt).transform([] { return Placed{}; }); };
    return found != nil                    ? std::expected<Placed, Failure>{Placed{.resource = found}}
           : !stated                       ? failure(Cause::invalid, "a prepared resource states no plan that makes it")
           : ahead_ && !(present && dated) ? later()
                                           : make();
}

auto Queue::Lowering::advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
    -> std::expected<Placed, Failure> {
    constexpr auto number = [](const Stream::Pair& pair) static { return pair.content.pair; };
    const auto before = std::ranges::find(pairs, content.pair, number);
    const bool held = before != pairs.end();
    const bool same = held && alike(before->content, content);
    const auto keep = [&](id<MTLResource> next) {
        auto& working = streams_[operation.stream];
        std::erase_if(working, [&](const Stream::Pair& pair) { return pair.content.pair == content.pair; });
        auto kept = content;
        kept.regions = nullptr;
        kept.region_count = 0U;
        const bool reusable = same && !operation.allocate && content.region_count == 0U && objc_getAssociatedObject(before->held, @selector(placementSparsePageSize)) == nil;
        working.push_back({.content = kept, .held = next, .spare = reusable ? before->held : nil});
        return Placed{.resource = next};
    };
    const auto write = [&] {
        return (content.region_count != 0U     ? sparse(content, use.usage)
                : same && before->spare != nil ? std::expected<id<MTLResource>, Failure>{before->spare}
                                               : lasting(operation, content, every_usage))
            .transform(keep);
    };
    const auto alone = [&] {
        const bool wanted = includes(operation.request.wanted, content.role);
        const auto given = served(operation, plan, content).transform([&](const Bound& stated) { return stated.resource != nil || (wanted && stated.passed == 0U); }).value_or(false);
        return given ? supplied(operation, content, use) : std::expected<Placed, Failure>{Placed{}};
    };
    return operation.stream == nullptr ? alone() : use.written ? write() : Placed{.resource = held ? before->held : nil};
}

auto Queue::Lowering::serve(Section& section) -> std::expected<void, Failure> {
    const Operation& operation = section.operation;
    return each(std::views::zip(resources_of(section.plan), section.placed), [&](const auto& row) {
        const auto& [content, place] = row;
        const auto given = operation.stream != nullptr && place.resource != nil ? served(operation, section.plan, content) : std::nullopt;
        return each(given, [&](Bound& into) -> std::expected<void, Failure> {
            const bool wanted = includes(operation.request.wanted, content.role);
            const auto copied = [&] {
                const auto from = static_cast<id<MTLTexture>>(place.resource);
                const bool same = !is_buffer(content) && fits(into.resource, into.offset, content, true) && static_cast<id<MTLTexture>>(into.resource).pixelFormat == from.pixelFormat;
                return valid({{.holds = same, .reason = "a kept picture can be copied into a texture of its own size and format alone"}})
                    .transform([&] { section.after.emplace_back(Copy{.from = from, .into = static_cast<id<MTLTexture>>(into.resource)}); })
                    .transform_error([&](Failure refusal) { return detailed(std::move(refusal), SCHEDULING_ERROR_ROLE_KEY, content.role); });
            };
            const auto passed = [&] -> std::expected<void, Failure> {
                kept_.insert_or_assign(into.passed, place.resource);
                return {};
            };
            const auto handed = [&] -> std::expected<void, Failure> {
                handed_.emplace_back(into, place.resource);
                return {};
            };
            return into.passed != 0U ? passed() : into.resource != nil ? copied() : wanted ? handed() : std::expected<void, Failure>{};
        });
    });
}

auto Queue::Lowering::share() -> std::expected<void, Failure> {
    std::vector<Need> needs{};
    std::map<std::uint32_t, std::size_t> numbers{};
    const auto demand = [&](Section& section, const scheduling_resource& content, const Use& use, Placed& place, std::uint32_t number) {
        const auto format = content.format == scheduling_format_any ? bound(section.operation, content.role).transform(&Bound::format).value_or(scheduling_format_any) : content.format;
        const auto [entry, added] = number != 0U ? numbers.try_emplace(number, needs.size()) : std::pair{numbers.end(), true};
        auto& need = added ? needs.emplace_back(Need{.content = content, .alive = {.first = std::numeric_limits<std::size_t>::max(), .last = 0U}}) : needs[entry->second];
        const auto known = need.content.format;
        const auto& decides = use.written || !need.filled ? content : need.content;
        need.content = decides;
        need.content.format = decides.format != scheduling_format_any ? decides.format : format != scheduling_format_any ? format : known;
        need.usage |= use.usage;
        need.alive = {.first = std::min(need.alive.first, section.first + *use.first), .last = std::max(need.alive.last, section.first + use.last)};
        need.filled = need.filled || use.written || number == 0U;
        need.places.push_back(std::ref(place));
    };
    std::ranges::for_each(sections_ | std::views::filter([&](const Section& section) { return !ahead_ || section.prepares; }), [&](Section& section) {
        std::ranges::for_each(std::views::zip(resources_of(section.plan), section.uses, section.placed), [&](const auto& row) -> void {
            const auto& [content, use, place] = row;
            const auto number = use.first && place.resource == nil ? shared(section, content) : std::nullopt;
            const auto known = number ? kept_.find(*number) : kept_.end();
            place.resource = known != kept_.end() ? known->second : place.resource;
            std::ranges::for_each(std::views::repeat(number.value_or(0U), number && place.resource == nil ? 1 : 0), [&](std::uint32_t stated) { demand(section, content, use, place, stated); });
        });
    });
    const auto request = [](const Need& need) static -> std::expected<Transient, Failure> {
        const bool buffered = is_buffer(need.content);
        return valid({{.holds = need.filled, .reason = "an operation reads a passed picture that none before it fills"},
                         {.holds = buffered || need.content.format != scheduling_format_any, .reason = "a passed picture has no format"}})
            .transform(
                [&] { return Transient{.content = buffered ? decltype(Transient::content){static_cast<std::size_t>(need.content.bytes)} : shape_of(need.content, need.usage), .alive = need.alive}; });
    };
    return traverse(needs, request).and_then([&](const std::vector<Transient>& requests) {
        scratch_key_ = std::ranges::fold_left(needs, Digest{}, [](Digest held, const Need& need) static {
            const auto& content = need.content;
            const std::array numbers_of{
                std::uint64_t{content.kind},
                std::uint64_t{content.format},
                std::uint64_t{content.extent[0]},
                std::uint64_t{content.extent[1]},
                std::uint64_t{content.extent[2]},
                std::uint64_t{content.levels},
                content.bytes,
                std::uint64_t{need.usage},
                std::uint64_t{need.alive.first},
                std::uint64_t{need.alive.last}
            };
            return held.add(std::as_bytes(std::span{numbers_of}));
        }).value();
        auto known = cache_->take(scratch_key_);
        const auto place = [&](Transients made) {
            scratch_ = std::move(made);
            std::ranges::for_each(std::views::zip(needs, scratch_.resources), [](const auto& row) static {
                const auto& [need, resource] = row;
                std::ranges::for_each(need.places, [&](Placed& into) { into.resource = resource; });
            });
        };
        const auto open = [&] { return requests.empty() ? std::expected<Transients, Failure>{} : Transients::open(memory_, requests); };
        return data::outcomes::present(std::move(known), open).transform(place);
    });
}

// --- [PASSES]

auto Queue::Lowering::entered(const Section& section, std::vector<Step>& steps, Pass_targets& open) const -> std::expected<void, Failure> {
    constexpr auto same = [](const Target& held, const Target& next) static { return held.texture == next.texture && held.level == next.level && held.plane == next.plane && !next.cleared; };
    const auto zeroed = [&](std::size_t index) {
        const auto cleared = [&](const auto& row) {
            const auto& [content, use, place] = row;
            const bool starts = content.zeroed != 0U && use.first == index && place.resource != nil;
            return starts ? std::optional<Step>{Fill{.range = {.buffer = static_cast<id<MTLBuffer>>(place.resource), .offset = place.offset, .length = content.bytes}}} : std::nullopt;
        };
        steps.append_range(std::views::zip(resources_of(section.plan), section.uses, section.placed) | std::views::transform(cleared) | std::views::join);
    };
    const auto accesses = [&](const scheduling_pass& pass, bool drawn) {
        std::vector<Access> found{};
        touch(pass, [&](std::uint32_t place, scheduling_access access, MTLTextureUsage usage) {
            const auto held = (usage == MTLTextureUsageRenderTarget) == drawn ? filled(place_of(section, place).resource) : std::nullopt;
            found.append_range(held | std::views::transform([&](id<MTLResource> resource) { return Access{.resource = resource, .written = drawn || access != scheduling_access_read}; }));
        });
        const auto& reached = section.operation.get().reached;
        found.append_range(reached | std::views::take(drawn ? 0UZ : reached.size()) | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource}; }));
        return found;
    };
    return each(std::views::enumerate(passes_of(section.plan)), [&](const auto& row) {
        const auto& [index, pass] = row;
        zeroed(static_cast<std::size_t>(index));
        return step_of(section, pass).transform([&](Step step) {
            const auto drawn = step.drawing();
            const auto last = steps.empty() ? std::nullopt : steps.back().drawing();
            const auto bound = drawn ? accesses(pass, false) : std::vector<Access>{};
            const bool joins = drawn && last && std::ranges::equal(last->colors, drawn->colors, same) && std::ranges::equal(last->depth, drawn->depth, same) && !open.meets(bound);
            auto touched = joins ? std::move(open.touched) : drawn ? accesses(pass, true) : std::vector<Access>{};
            touched.append_range(bound);
            open.touched = std::move(touched);
            joins ? last->draws.append_range(drawn->draws | std::views::as_rvalue) : steps.push_back(std::move(step));
        });
    }).transform([&] {
          steps.append_range(section.after);
      }).transform_error([&](Failure failure) { return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, section.index); });
}

auto Queue::Lowering::step_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Step, Failure> {
    return pass_of(section, stated).and_then([&](Pass pass) {
        return stated.draw != nullptr ? drawing_of(section, stated, *stated.draw, std::move(pass)) : std::expected<Step, Failure>{std::move(pass)};
    });
}

auto Queue::Lowering::pass_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Pass, Failure> {
    return bound_at(section, stated, scheduling_stage_main).transform([&](Pass pass) {
        const auto& [across, down, deep] = stated.group;
        const auto [resource, offset] = place_of(section, stated.counted);
        pass.kernel = kernel_of(section, stated);
        pass.grid = size_of(stated.grid);
        pass.origin = size_of(stated.origin);
        pass.unit = stated.unit;
        pass.reached.append_range(section.operation.get().reached);
        pass.group = across != 0U ? std::optional{MTLSizeMake(across, std::max(down, 1U), std::max(deep, 1U))} : std::nullopt;
        pass.weight = stated.weight > 0.0F ? static_cast<double>(stated.weight) : 1.0;
        pass.cut = stated.cut;
        pass.counted = filled(static_cast<id<MTLBuffer>>(resource)).transform([&](id<MTLBuffer> buffer) { return Range{.buffer = buffer, .offset = offset + stated.counted_offset}; });
        return pass;
    });
}

auto Queue::Lowering::drawing_of(const Section& section, const scheduling_pass& stated, const scheduling_draw& drawn, Pass pass) const -> std::expected<Step, Failure> {
    const auto depth = borrowed(drawn.depth);
    const auto targets = borrowed(drawn.targets, drawn.target_count);
    const auto target = [&](const scheduling_target& into) -> std::expected<Target, Failure> {
        const auto texture = static_cast<id<MTLTexture>>(place_of(section, into.resource).resource);
        return valid({{.holds = texture != nil || lent_, .cause = Cause::missing, .reason = "a draw lacks a target"}}).transform([&] {
            return Target{
                .texture = texture,
                .level = std::max(into.level, 1U) - 1U,
                .plane = std::max(into.plane, 1U) - 1U,
                .cleared = into.access == scheduling_access_written,
                .clear = simd_make_float4(into.clear.x, into.clear.y, into.clear.z, into.clear.w)
            };
        });
    };
    const auto size = [&](const scheduling_target& into) {
        const auto& extent = resources_of(section.plan)[into.resource - 1U].extent;
        return MTLSizeMake(extent[0], extent[1], 1U);
    };
    const auto writes = [&](const scheduling_argument& argument) {
        const bool changes = argument.access != scheduling_access_read && (argument.kind == scheduling_argument_kind_texture || argument.kind == scheduling_argument_kind_buffer);
        return changes ? filled(place_of(section, argument.resource).resource) : std::nullopt;
    };
    constexpr auto formed = [](const scheduling_target& into, const Target& color) static {
        return Color_target{.format = color.texture.pixelFormat, .blend = into.blend, .written = into.access != scheduling_access_read};
    };
    const auto first = targets.empty() ? depth : borrowed(targets.data());
    pass.written.append_range(borrowed(stated.arguments, stated.argument_count) | std::views::transform(writes) | std::views::join);
    Drawing drawing{.size = first.transform(size).value_or(MTLSize{}), .draws = {Draw{.pass = std::move(pass)}}};
    auto& draw = drawing.draws.front();
    const auto bound = [&](std::size_t stage) {
        return bound_at(section, stated, static_cast<scheduling_stage>(stage + 1U)).transform([&](Pass held) {
            draw.stages[stage] = {.textures = std::move(held.textures), .arguments = std::move(held.arguments)};
            draw.pass.reached.append_range(held.reached);
            draw.pass.written.append_range(held.written);
            draw.pass.memory.append_range(held.memory);
        });
    };
    return traverse(targets, target)
        .and_then([&](std::vector<Target> colors) {
            draw.pass.kernel.raster = Raster{
                .vertex = drawn.vertex,
                .object = spelled(drawn.object),
                .targets = std::views::zip_transform(formed, targets, colors) | std::ranges::to<std::vector>(),
                .primitive = drawn.primitive,
                .comparison = depth ? drawn.comparison : scheduling_comparison_always,
                .deepens = depth && depth->access != scheduling_access_read
            };
            drawing.colors = std::move(colors);
            return each(depth, [&](const scheduling_target& into) { return target(into).transform([&](Target held) { drawing.depth = held; }); });
        })
        .and_then([&] { return each(std::views::indices(draw.stages.size()), bound); })
        .transform([&] -> Step { return std::move(drawing); });
}

// --- [MEASURING]

auto Queue::Lowering::timed(const Queue& queue, const Submission& trial, const Section& section, std::size_t index) const -> std::expected<double, Failure> {
    const auto& stated = passes_of(section.plan)[index];
    auto direct = stated;
    std::ranges::for_each(direct.grid, [counted = stated.counted != 0U](std::uint32_t& side) { side = counted ? std::max(side, 1U) : side; });
    direct.counted = 0U;
    direct.cut = stated.counted != 0U ? scheduling_axis_flags_none : stated.cut;
    const auto blank = [&] {
        Section spared{.operation = section.operation, .index = section.index, .plan = section.plan, .uses = {}, .placed = std::vector<Placed>(section.placed.size())};
        std::map<std::uint32_t, MTLTextureUsage> touched{};
        touch(direct, [&](std::uint32_t place, scheduling_access, MTLTextureUsage usage) { touched[place] |= usage; });
        touched.erase(0U);
        return each(touched, [&](const auto& row) {
            const auto& [place, usage] = row;
            const auto& content = resources_of(section.plan)[place - 1U];
            const auto given = content.source == scheduling_source_caller ? bound(section.operation, content.role).value_or(Bound{}) : Bound{};
            return allocated(memory_, concrete(content, given, section.operation.get().request), usage).transform([&](id<MTLResource> made) { spared.placed[place - 1U].resource = made; });
        }).and_then([&] {
              return step_of(spared, direct);
          }).and_then([&](const Step& step) { return queue.prepare(std::span{&step, 1UZ}, trial); });
    };
    const auto smaller = [&]() -> std::expected<void, Failure> {
        const Operation& operation = section.operation;
        const auto reduce = [&](this const auto& self, scheduling_request request) -> std::expected<void, Failure> {
            auto& side = request.width >= request.height ? request.width : request.height;
            const auto half = [&] {
                side -= side / 2U;
                const Operation small{.planner = operation.planner, .record = operation.record, .request = request, .library = operation.library, .resources = operation.resources};
                Lowering probe{queue, true, false};
                auto kept = section.kept;
                const auto model = probe.planned(small, {}, kept);
                const auto measure = [&](const scheduling_plan& plan) -> std::expected<void, Failure> {
                    const Section reduced{.operation = small, .index = section.index, .plan = plan, .uses = {}, .placed = std::vector<Placed>(plan.resource_count), .kept = kept};
                    const auto passes = passes_of(plan);
                    const auto matches = [&](const scheduling_pass& pass) {
                        const auto wanted = kernel_of(section, stated);
                        const auto found = kernel_of(reduced, pass);
                        return pass.draw == nullptr && pass.unit == stated.unit && std::ranges::equal(pass.group, stated.group) && !(wanted < found) && !(found < wanted);
                    };
                    const auto sample = [&] {
                        const auto& pass = passes[index];
                        const bool shrinks = std::ranges::equal(pass.grid, stated.grid, std::less_equal{}) && !std::ranges::equal(pass.grid, stated.grid);
                        return shrinks ? probe.timed(queue, trial, reduced, index).transform([](double) static {}) : self(request);
                    };
                    return index < passes.size() && matches(passes[index]) ? sample() : std::expected<void, Failure>{};
                };
                return model ? measure(model->get()) : std::expected<void, Failure>{};
            };
            return side > 1U ? half() : std::expected<void, Failure>{};
        };
        return operation.planner != nullptr ? reduce(operation.request) : std::expected<void, Failure>{};
    };
    const auto measure = [&](const Step& step) {
        const auto measured = [&](const Demand& demand) -> std::expected<Demand, Failure> {
            const auto grow = [&] { return data::outcomes::require(!demand.constrained, smaller).and_then([&] { return ahead_ ? blank() : std::expected<Demand, Failure>{demand}; }); };
            const bool expensive = demand.indivisible > scheduling_pace_resolve(trial.pace).timeout;
            return demand.unmeasured != 0U ? grow()
                   : expensive             ? failure(Cause::unsupported, std::format("'{}' cannot be divided to finish before the timeout", stated.function))
                                           : std::expected<Demand, Failure>{demand};
        };
        return queue.demand(std::span{&step, 1UZ}).and_then(measured);
    };
    return (stated.draw != nullptr ? blank() : step_of(section, direct).and_then(measure)).transform([](const Demand& demand) static { return demand.seconds; });
}

auto Queue::Lowering::timed(const Queue& queue, const Submission& trial) const -> std::expected<double, Failure> {
    auto active = sections_ | std::views::filter([this](const Section& section) { return !section.prepares && (ahead_ || section.operation.get().planner != nullptr); });
    std::vector<Kernel> kernels{};
    std::ranges::for_each(active, [&](const Section& section) {
        kernels.append_range(passes_of(section.plan) | std::views::filter([](const scheduling_pass& pass) static {
            return pass.draw == nullptr;
        }) | std::views::transform([&](const scheduling_pass& pass) { return kernel_of(section, pass); }));
    });
    std::map<std::size_t, double> longest{};
    const auto measured = [&](const Section& section) {
        const auto passes = passes_of(section.plan);
        auto indices = std::views::indices(passes.size()) | std::views::filter([&](std::size_t index) { return ahead_ || passes[index].draw == nullptr; });
        return fold(indices, 0.0, [&](double held, std::size_t index) { return timed(queue, trial, section, index).transform([held](double seconds) { return held + seconds; }); })
            .transform([&](double seconds) {
                auto& most = longest[section.index];
                most = std::fmax(most, seconds);
            })
            .transform_error([&](Failure failure) { return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, section.index); });
    };
    return queue.prepare(kernels, borrowed(trial.cancelled)).and_then([&] { return each(active, measured); }).transform([&] {
        return std::ranges::fold_left(longest | std::views::values, 0.0, std::plus{});
    });
}

// --- [EXECUTION]

Queue::Queue(std::shared_ptr<State> state, std::uint64_t kept)
    : state_{std::move(state)}, cache_{std::make_shared<Cache>(memory(), kept)} {}

auto Queue::lowered(std::span<const Operation> operations, bool ahead, bool lent) const -> std::expected<std::shared_ptr<Lowering>, Failure> {
    auto lowering = std::make_shared<Lowering>(*this, ahead, lent);
    return each(std::views::enumerate(operations), [&](const auto& row) {
        const auto& [index, operation] = row;
        return lowering->state(operation, static_cast<std::size_t>(index));
    }).and_then([&] {
          return lowering->share();
      }).transform([&] { return std::move(lowering); });
}

auto Queue::recorded(std::span<const Operation> operations, bool marked, bool lent, std::optional<const Submission&> running) const -> std::expected<Recording, Failure> {
    return lowered(operations, false, lent).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        const auto measured = [&](const Submission& submission) {
            return lowering->timed(*this, {.pace = submission.pace, .cancelled = submission.cancelled, .memory = submission.memory}).transform([](double) static {});
        };
        return each(running, measured).and_then([&] { return lowering->steps(); }).and_then([&](std::vector<Step> steps) {
            const auto finished = [&](id<MTLBuffer> _Nullable mark) {
                const auto retire = [lowering, mark](const void*) {
                    const auto written = borrowed(static_cast<const std::uint32_t*>(mark.contents)).value_or(0U);
                    lowering->retire(mark == nil || written != 0U, written != 0U);
                };
                lowering->commit();
                return Recording{.steps = std::move(steps), .retained = std::shared_ptr<const void>{nullptr, retire}};
            };
            const auto watched = [&](id<MTLBuffer> mark) {
                *static_cast<std::uint32_t*>(mark.contents) = 0U;
                steps.emplace_back(Fill{.range = {.buffer = mark}, .value = 1U});
                return finished(mark);
            };
            return marked && cache_->keeps() ? buffer(memory(), sizeof(std::uint32_t), MTLResourceStorageModeShared).transform(watched) : std::expected<Recording, Failure>{finished(nil)};
        });
    });
}

auto Queue::steps(std::span<const Operation> operations) const -> std::expected<Recording, Failure> { return recorded(operations, true); }

auto Queue::prepare(std::span<const Operation> operations) const -> std::expected<double, Failure> {
    return lowered(operations, true).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        const auto made = lowering->steps().and_then(
            [&](const std::vector<Step>& steps) { return steps.empty() ? std::expected<void, Failure>{} : submit([&](Schedule& schedule) { return schedule.run(steps); }); });
        lowering->retire(made.has_value(), made.has_value());
        return made.and_then([&] { return lowering->timed(*this); });
    });
}

auto Queue::run(std::span<const Operation> operations, const Submission& submission) const -> std::expected<void, Failure> {
    return followed(operations,
        recorded(operations, true, false, submission).and_then([&](const Recording& recording) { return submit([&](Schedule& schedule) { return schedule.run(recording.steps); }, submission); }));
}

auto Queue::followed(std::span<const Operation> operations, std::expected<void, Failure> outcome) -> std::expected<void, Failure> {
    auto streams = operations | std::views::filter([&](const Operation& operation) { return !outcome && operation.stream != nullptr; }) | std::views::transform(&Operation::stream);
    std::ranges::for_each(streams, [](Stream* stream) static { stream->clear(); });
    return outcome;
}

}

#pragma clang assume_nonnull end
