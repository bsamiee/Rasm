#include "operations.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <array>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
#include <mutex>
#include <optional>
#include <ranges>
#include <string>
#include <utility>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "pace.h"
#include "plan.hpp"
#include "status.h"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::fold;
using data::outcomes::traverse;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto plan_bytes = 1UZ << 15U;
constexpr auto prepared_share = 8U;
constexpr auto unmeasured_seconds = 1.0e-9;
constexpr MTLTextureUsage every_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsageShaderAtomic;

template <auto Stated, auto Native>
constexpr bool agrees = std::to_underlying(Stated) == std::to_underlying(Native);

static_assert(agrees<scheduling_format_any, MTLPixelFormatInvalid> && agrees<scheduling_format_r8_unorm, MTLPixelFormatR8Unorm> && agrees<scheduling_format_r16_uint, MTLPixelFormatR16Uint>);
static_assert(agrees<scheduling_format_r16_float, MTLPixelFormatR16Float> && agrees<scheduling_format_r32_uint, MTLPixelFormatR32Uint> && agrees<scheduling_format_r32_float, MTLPixelFormatR32Float>);
static_assert(agrees<scheduling_format_rg16_float, MTLPixelFormatRG16Float> && agrees<scheduling_format_rgba8_unorm, MTLPixelFormatRGBA8Unorm>);
static_assert(agrees<scheduling_format_rg11b10_float, MTLPixelFormatRG11B10Float> && agrees<scheduling_format_rg32_uint, MTLPixelFormatRG32Uint>);
static_assert(agrees<scheduling_format_rg32_float, MTLPixelFormatRG32Float> && agrees<scheduling_format_rgba16_float, MTLPixelFormatRGBA16Float>);
static_assert(agrees<scheduling_format_rgba32_uint, MTLPixelFormatRGBA32Uint> && agrees<scheduling_format_rgba32_float, MTLPixelFormatRGBA32Float>);
static_assert(agrees<scheduling_format_depth32_float, MTLPixelFormatDepth32Float>);
static_assert(agrees<scheduling_constant_type_float, MTLDataTypeFloat> && agrees<scheduling_constant_type_int, MTLDataTypeInt> && agrees<scheduling_constant_type_uint, MTLDataTypeUInt>);
static_assert(agrees<scheduling_constant_type_bool, MTLDataTypeBool>);
static_assert(agrees<scheduling_comparison_less, MTLCompareFunctionLess> && agrees<scheduling_comparison_always, MTLCompareFunctionAlways>);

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
    const Operation& operation;
    std::size_t index;
    const scheduling_plan& plan;
    std::vector<Use> uses;
    std::vector<Placed> placed;
    std::vector<Step> after{};
    std::size_t first{};
    bool prepares{};
};

struct Prepared {
    std::optional<std::uint64_t> key;
    id<MTLResource> resource;
};

struct Handed {
    Bound& bound;
    id<MTLResource> resource;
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

auto resources_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_resource> { return viewed(plan.resources, plan.resource_count); }

auto passes_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_pass> { return viewed(plan.passes, plan.pass_count); }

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
    std::ranges::for_each(viewed(pass.arguments, pass.argument_count), [&](const scheduling_argument& argument) { std::invoke(visit, argument.resource, argument.access, usage_of(argument.access)); });
    std::ranges::for_each(borrowed(pass.draw), [&](const scheduling_draw& draw) {
        std::ranges::for_each(viewed(draw.targets, draw.target_count), target);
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

auto fits(id<MTLResource> resource, std::size_t offset, const scheduling_resource& content, bool written) -> bool {
    const auto room = [&] {
        const auto length = static_cast<id<MTLBuffer>>(resource).length;
        return offset <= length && length - offset >= content.bytes;
    };
    const auto pictured = [&] {
        const auto held = static_cast<id<MTLTexture>>(resource);
        const auto stated = shape_of(content, MTLTextureUsageUnknown);
        return held.textureType == stated.type
               && (!written
                   || (held.width == stated.extent.width && held.height == stated.extent.height && held.depth == stated.extent.depth && held.arrayLength == std::max(stated.slices, 1UZ)
                       && held.mipmapLevelCount >= stated.levels));
    };
    return is_buffer(content) ? [resource conformsToProtocol:@protocol(MTLBuffer)] && room() : [resource conformsToProtocol:@protocol(MTLTexture)] && pictured();
}

auto part_of(id<MTLTexture> _Nullable whole, const scheduling_argument& argument) -> std::expected<id<MTLTexture> _Nullable, Failure> {
    const auto selected = [&] {
        const auto levels = argument.level != 0U ? NSMakeRange(argument.level - 1U, 1U) : NSMakeRange(0U, whole.mipmapLevelCount);
        const auto planes = argument.plane != 0U ? NSMakeRange(argument.plane - 1U, 1U) : NSMakeRange(0U, whole.arrayLength);
        const auto type = argument.plane != 0U ? MTLTextureType2D : whole.textureType;
        return valid({{.holds = argument.plane == 0U || whole.textureType == MTLTextureType2DArray, .reason = "one slice of a volume cannot be bound by itself"},
                         {.holds = NSMaxRange(levels) <= whole.mipmapLevelCount && NSMaxRange(planes) <= whole.arrayLength, .reason = "a pass binds a level or a plane its texture lacks"}})
            .and_then([&] { return required<id<MTLTexture>>([whole newTextureViewWithPixelFormat:whole.pixelFormat textureType:type levels:levels slices:planes], nil, "no view of a texture"); });
    };
    return whole == nil || (argument.level == 0U && argument.plane == 0U) ? std::expected<id<MTLTexture> _Nullable, Failure>{whole} : selected();
}

// --- [FAILURES]

auto detailed(Failure failure, const char* key, std::uint64_t place) -> Failure {
    failure.details.push_back({.key = key, .value = static_cast<double>(place)});
    return failure;
}

auto refused(const scheduling_refusal& refusal) -> std::unexpected<Failure> {
    const auto& [control, value, least, most, row, _] = refusal;
    const auto stated = [&] {
        auto reason = failure(Cause::invalid, std::format("{} is {}, outside {} to {}", control, value, least, most)).error();
        reason.place = control;
        reason.details = {
            {.key = SCHEDULING_ERROR_CONTROL_KEY, .value = std::string{control}},
            {.key = SCHEDULING_ERROR_VALUE_KEY, .value = value},
            {.key = SCHEDULING_ERROR_LEAST_KEY, .value = least},
            {.key = SCHEDULING_ERROR_MOST_KEY, .value = most}
        };
        return std::unexpected{row != 0U ? detailed(std::move(reason), SCHEDULING_ERROR_ROW_KEY, row - 1U) : std::move(reason)};
    };
    return control != nullptr ? stated() : failure(Cause::out_of_memory, "a plan does not fit in memory");
}

// --- [PLANNING]

[[clang::no_sanitize("function")]] auto ask(const Operation& operation, const scheduling_request& request, std::span<std::byte> storage, scheduling_refusal& refusal) -> std::size_t {
    return operation.planner(operation.record, &request, storage.data(), storage.size(), &refusal);
}

auto plan_in(std::span<const std::byte> storage [[clang::lifetimebound]]) -> const scheduling_plan& { return *static_cast<const scheduling_plan*>(static_cast<const void*>(storage.data())); }

}

// --- [CACHE]

class Executor::Cache {
public:
    explicit Cache(std::uint64_t limit)
        : limit_{limit} {}

    auto find(std::uint64_t key) -> id<MTLResource> _Nullable {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find(entries_, key, &Entry::key);
        const bool known = found != entries_.end();
        std::ranges::rotate(entries_.begin(), found, known ? std::ranges::next(found) : found);
        return known ? entries_.front().resources.front() : nil;
    }

    auto take(std::uint64_t key) -> std::vector<id<MTLResource>> {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find(entries_, key, &Entry::key);
        const auto taken = [&] {
            auto resources = std::move(found->resources);
            entries_.erase(found);
            return resources;
        };
        return found != entries_.end() ? taken() : std::vector<id<MTLResource>>{};
    }

    auto keep(std::uint64_t key, std::vector<id<MTLResource>> resources) -> void {
        const auto bytes = std::ranges::fold_left(resources, std::uint64_t{}, [](std::uint64_t held, id<MTLResource> resource) static {
            return resource.heap != nil ? std::max<std::uint64_t>(held, resource.heap.size) : held + resource.allocatedSize;
        });
        const std::unique_lock held{lock_};
        entries_.insert(entries_.begin(), {.key = key, .resources = std::move(resources), .bytes = bytes});
        std::uint64_t total{};
        entries_.erase(std::ranges::find_if(entries_, [&](const Entry& entry) { return (total += entry.bytes) > limit_; }), entries_.end());
    }

private:
    struct Entry {
        std::uint64_t key;
        std::vector<id<MTLResource>> resources;
        std::uint64_t bytes;
    };

    std::uint64_t limit_;
    std::mutex lock_{};
    std::vector<Entry> entries_{};
};

// --- [LOWERING]

class Executor::Lowering {
public:
    Lowering(Queue& queue, std::shared_ptr<Cache> cache, bool ahead)
        : queue_{queue}, cache_{std::move(cache)}, ahead_{ahead} {}

    auto prepares() const -> bool { return !fresh_.empty(); }

    auto state(const Operation& operation, std::size_t index) -> std::expected<void, Failure> {
        const auto pairs = operation.stream != nullptr ? streams_.try_emplace(operation.stream, operation.stream->pairs_).first->second : std::vector<Stream::Pair>{};
        const auto held = std::ranges::fold_left(pairs, std::uint64_t{}, [](std::uint64_t bits, const Stream::Pair& pair) static { return bits | pair_bit(pair.content); });
        const auto place = [&](std::uint64_t kept) { return planned(operation, pairs, kept).and_then([&](const scheduling_plan& plan) { return placed(operation, index, plan, pairs, {}); }); };
        return (ahead_ && operation.stream != nullptr ? place(0U).and_then([&] { return place(~std::uint64_t{}); }) : place(held)).transform_error([index](Failure failure) {
            return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, index);
        });
    }

    auto share() -> std::expected<void, Failure>;

    auto steps() const -> std::expected<std::vector<Step>, Failure> {
        std::vector<Step> stated{};
        return each(sections_, [&](const Section& section) { return entered(section, stated); }).transform([&] { return std::move(stated); });
    }

    auto steps(bool preparing) const -> std::expected<std::vector<Step>, Failure> {
        std::vector<Step> stated{};
        return each(sections_ | std::views::filter([preparing](const Section& section) { return section.prepares == preparing; }), [&](const Section& section) {
            return entered(section, stated);
        }).transform([&] { return std::move(stated); });
    }

    auto commit() -> void {
        std::ranges::for_each(streams_, [](auto& row) static { row.first->pairs_ = row.second; });
        std::ranges::for_each(handed_, [](const Handed& made) static { made.bound.resource = made.resource; });
    }

    auto abandon() const -> void {
        std::ranges::for_each(streams_, [](const auto& row) static { row.first->clear(); });
    }

    auto retire(bool proven) -> void {
        std::ranges::for_each(std::views::single(std::exchange(scratch_, {})) | std::views::filter(std::not_fn(&std::vector<id<MTLResource>>::empty)),
            [&](auto resources) { cache_->keep(scratch_key_, std::move(resources)); });
        std::ranges::for_each(
            std::exchange(fresh_, {}) | std::views::filter([proven](const Prepared& made) { return proven && made.key; }), [&](const Prepared& made) { cache_->keep(*made.key, {made.resource}); });
    }

private:
    auto planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure>;
    auto placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::optional<Made> made) -> std::expected<void, Failure>;
    auto supplied(const Operation& operation, const scheduling_resource& content, const Use& use) -> std::expected<Placed, Failure>;
    auto prepared(const Operation& operation, std::size_t index, const scheduling_resource& content) -> std::expected<Placed, Failure>;
    auto advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
        -> std::expected<Placed, Failure>;
    auto serve(Section& section) -> std::expected<void, Failure>;
    auto entered(const Section& section, std::vector<Step>& steps) const -> std::expected<void, Failure>;
    auto pass_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Step, Failure>;

    auto lasting(const Operation& operation, const scheduling_resource& content, MTLTextureUsage usage) const -> std::expected<id<MTLResource>, Failure> {
        return operation.allocate ? operation.allocate(content, shape_of(content, usage)) : allocated(queue_.memory(), content, usage);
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
        const bool held = ((operation.request.held >> content.role) & 1U) != 0U;
        return content.source == scheduling_source_next && !stated && !held ? bound(operation, content.role) : std::nullopt;
    }

    static auto shared(const Section& section, const scheduling_resource& content) -> std::optional<std::uint32_t> {
        const auto given = content.source == scheduling_source_caller ? bound(section.operation, content.role) : served(section.operation, section.plan, content);
        const auto number = given.transform(&Bound::passed).value_or(0U);
        const bool alone = content.source == scheduling_source_scratch || (content.source == scheduling_source_next && section.operation.stream == nullptr);
        return alone || number != 0U ? std::optional{number} : std::nullopt;
    }

    Queue& queue_;
    std::shared_ptr<Cache> cache_;
    bool ahead_;
    std::vector<std::vector<std::byte>> plans_{};
    std::vector<Section> sections_{};
    std::map<Stream*, std::vector<Stream::Pair>> streams_{};
    std::map<std::uint32_t, id<MTLResource>> kept_{};
    std::vector<Prepared> fresh_{};
    std::vector<Handed> handed_{};
    std::vector<id<MTLResource>> scratch_{};
    std::uint64_t scratch_key_{};
    std::size_t passes_{};
};

// --- [PLANS]

auto Executor::Lowering::planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
    const auto known = [&](const scheduling_plan& plan) {
        return valid(
            {{.holds = in_range(plan), .reason = "a pass names a resource its plan lacks"}, {.holds = ahead_ || lost(plan, pairs) == 0U, .reason = "a plan reads a frame its stream does not hold"}})
            .transform([&] { return std::cref(plan); });
    };
    const auto answer = [&](this const auto& self, scheduling_request request, std::vector<std::byte> storage) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
        scheduling_refusal refusal{};
        const auto needed = ask(operation, request, storage, refusal);
        const auto again = [&](std::uint64_t bits) {
            request.kept = bits;
            storage.resize(std::max(needed, storage.size()));
            return self(request, std::move(storage));
        };
        const auto stated = [&] {
            const auto changed = ahead_ ? 0U : lost(plan_in(storage), pairs) & request.kept;
            return changed != 0U ? again(request.kept & ~changed) : known(plan_in(plans_.emplace_back(std::move(storage))));
        };
        return needed == 0U ? refused(refusal) : needed > storage.size() ? again(request.kept) : stated();
    };
    const auto asked = [&] {
        auto request = operation.request;
        request.kept = kept;
        return answer(request, std::vector<std::byte>(plan_bytes));
    };
    return operation.planner != nullptr ? asked() : known(*static_cast<const scheduling_plan*>(operation.record));
}

auto Executor::Lowering::placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::optional<Made> made)
    -> std::expected<void, Failure> {
    const auto uses = uses_of(plan);
    const auto resolved = [&](const auto& row) -> std::expected<Placed, Failure> {
        const auto& [content, use] = row;
        switch (content.source) {
        case scheduling_source_scratch:
            return Placed{};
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
        auto& section =
            sections_.emplace_back(Section{.operation = operation, .index = index, .plan = plan, .uses = uses, .placed = std::move(places), .first = passes_, .prepares = made.has_value()});
        passes_ += plan.pass_count;
        return serve(section);
    });
}

// --- [RESOURCES]

auto Executor::Lowering::supplied(const Operation& operation, const scheduling_resource& content, const Use& use) -> std::expected<Placed, Failure> {
    const auto given = bound(operation, content.role);
    const auto named = [&](Failure refusal) { return detailed(std::move(refusal), SCHEDULING_ERROR_ROLE_KEY, content.role); };
    const auto held = [&] -> std::expected<Placed, Failure> {
        return valid({{.holds = fits(given->resource, given->offset, content, use.written), .reason = "a resource is of another kind or size than its operation states"}}).transform([&] {
            return Placed{.resource = given->resource, .offset = given->offset};
        });
    };
    const auto made = [&] {
        return lasting(operation, content, use.usage).transform([&](id<MTLResource> resource) {
            handed_.push_back({.bound = *given, .resource = resource});
            return Placed{.resource = resource};
        });
    };
    const auto absent = [&] -> std::expected<Placed, Failure> { return failure(Cause::missing, "an operation lacks a resource it reads or fills"); };
    const bool waits = given && given->passed != 0U;
    return (waits || (ahead_ && (!given || given->resource == nil)) ? std::expected<Placed, Failure>{Placed{}}
            : !given                                                ? absent()
            : given->resource != nil                                ? held()
            : use.written                                           ? made()
                                                                    : absent())
        .transform_error(named);
}

auto Executor::Lowering::prepared(const Operation& operation, std::size_t index, const scheduling_resource& content) -> std::expected<Placed, Failure> {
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
        return allocated(queue_.memory(), content, every_usage).and_then([&](id<MTLResource> resource) {
            return placed(operation, index, *stated, {}, Made{.role = content.role, .resource = resource}).transform([&] {
                fresh_.push_back({.key = dated ? std::optional{key} : std::nullopt, .resource = resource});
                return Placed{.resource = resource};
            });
        });
    };
    return found != nil || (ahead_ && !present) ? std::expected<Placed, Failure>{Placed{.resource = found}}
           : !stated                            ? failure(Cause::invalid, "a prepared resource states no plan that makes it")
                                                : make();
}

auto Executor::Lowering::advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
    -> std::expected<Placed, Failure> {
    constexpr auto number = [](const Stream::Pair& pair) static { return pair.content.pair; };
    const auto before = std::ranges::find(pairs, content.pair, number);
    const bool held = before != pairs.end();
    const bool same = held && alike(before->content, content);
    const auto keep = [&](id<MTLResource> next) {
        auto& working = streams_[operation.stream];
        std::erase_if(working, [&](const Stream::Pair& pair) { return pair.content.pair == content.pair; });
        working.push_back({.content = content, .held = next, .spare = same && !operation.allocate ? before->held : nil});
        return Placed{.resource = next};
    };
    const auto write = [&] { return (same && before->spare != nil ? std::expected<id<MTLResource>, Failure>{before->spare} : lasting(operation, content, every_usage)).transform(keep); };
    const auto alone = [&] {
        const bool wanted = ((operation.request.wanted >> content.role) & 1U) != 0U;
        const auto given = served(operation, plan, content).transform([&](const Bound& stated) { return stated.resource != nil || (wanted && stated.passed == 0U); }).value_or(false);
        return given ? supplied(operation, content, use) : std::expected<Placed, Failure>{Placed{}};
    };
    return ahead_ ? std::expected<Placed, Failure>{Placed{}} : operation.stream == nullptr ? alone() : use.written ? write() : Placed{.resource = held ? before->held : nil};
}

auto Executor::Lowering::serve(Section& section) -> std::expected<void, Failure> {
    const auto& operation = section.operation;
    return each(std::views::zip(resources_of(section.plan), section.placed), [&](const auto& row) {
        const auto& [content, place] = row;
        const auto given = operation.stream != nullptr && place.resource != nil ? served(operation, section.plan, content) : std::nullopt;
        return each(given, [&](Bound& into) -> std::expected<void, Failure> {
            const bool wanted = ((operation.request.wanted >> content.role) & 1U) != 0U;
            const auto copied = [&] {
                const auto from = static_cast<id<MTLTexture>>(place.resource);
                const bool same = !is_buffer(content) && fits(into.resource, into.offset, content, true) && static_cast<id<MTLTexture>>(into.resource).pixelFormat == from.pixelFormat;
                return valid({{.holds = same, .reason = "a kept picture can be copied into a texture of its own size and format alone"}})
                    .transform([&] { section.after.push_back(Copy{.from = from, .into = static_cast<id<MTLTexture>>(into.resource)}); })
                    .transform_error([&](Failure refusal) { return detailed(std::move(refusal), SCHEDULING_ERROR_ROLE_KEY, content.role); });
            };
            const auto passed = [&] -> std::expected<void, Failure> {
                kept_.insert_or_assign(into.passed, place.resource);
                return {};
            };
            const auto handed = [&] -> std::expected<void, Failure> {
                handed_.push_back({.bound = into, .resource = place.resource});
                return {};
            };
            return into.passed != 0U ? passed() : into.resource != nil ? copied() : wanted ? handed() : std::expected<void, Failure>{};
        });
    });
}

auto Executor::Lowering::share() -> std::expected<void, Failure> {
    std::vector<Need> needs{};
    std::map<std::uint32_t, std::size_t> numbers{};
    const auto demand = [&](Section& section, const scheduling_resource& content, const Use& use, Placed& place, std::uint32_t number) {
        const auto format = content.format == scheduling_format_any ? bound(section.operation, content.role).transform(&Bound::format).value_or(scheduling_format_any) : content.format;
        const auto [entry, added] = number != 0U ? numbers.try_emplace(number, needs.size()) : std::pair{numbers.end(), true};
        auto& need = added ? needs.emplace_back(Need{.content = content, .alive = {.first = std::numeric_limits<std::size_t>::max(), .last = 0U}}) : needs[entry->second];
        const auto known = need.content.format;
        need.content = use.written || !need.filled ? content : need.content;
        need.content.format = need.content.format != scheduling_format_any ? need.content.format : format != scheduling_format_any ? format : known;
        need.usage |= use.usage;
        need.alive = {.first = std::min(need.alive.first, section.first + *use.first), .last = std::max(need.alive.last, section.first + use.last)};
        need.filled = need.filled || use.written || number == 0U;
        need.places.push_back(std::ref(place));
    };
    std::ranges::for_each(sections_ | std::views::filter([&](const Section& section) { return !ahead_ || section.prepares; }), [&](Section& section) {
        std::ranges::for_each(std::views::zip(resources_of(section.plan), section.uses, section.placed), [&](const auto& row) {
            const auto& [content, use, place] = row;
            const auto number = use.first && place.resource == nil ? shared(section, content) : std::nullopt;
            const auto known = number ? kept_.find(*number) : kept_.end();
            place = known != kept_.end() ? Placed{.resource = known->second} : place;
            std::ranges::for_each(known != kept_.end() ? std::nullopt : number, [&](std::uint32_t stated) { demand(section, content, use, place, stated); });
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
        auto known = requests.empty() ? std::vector<id<MTLResource>>{} : cache_->take(scratch_key_);
        const auto place = [&](std::vector<id<MTLResource>> resources) {
            scratch_ = std::move(resources);
            std::ranges::for_each(std::views::zip(needs, scratch_), [](const auto& row) static {
                const auto& [need, resource] = row;
                std::ranges::for_each(need.places, [&](Placed& into) { into.resource = resource; });
            });
        };
        const auto open = [&] { return Transients::open(queue_.memory(), requests).transform([](Transients made) static { return std::move(made.resources); }); };
        return (known.empty() && !requests.empty() ? open() : std::expected<std::vector<id<MTLResource>>, Failure>{std::move(known)}).transform(place);
    });
}

// --- [PASSES]

auto Executor::Lowering::entered(const Section& section, std::vector<Step>& steps) const -> std::expected<void, Failure> {
    const auto zeroed = [&](std::size_t index) {
        const auto cleared = [&](const auto& row) {
            const auto& [content, use, place] = row;
            const bool starts = content.zeroed != 0U && use.first == index && place.resource != nil;
            return starts ? std::optional<Step>{Fill{.range = {.buffer = static_cast<id<MTLBuffer>>(place.resource), .offset = place.offset, .length = content.bytes}}} : std::nullopt;
        };
        steps.append_range(std::views::zip(resources_of(section.plan), section.uses, section.placed) | std::views::transform(cleared) | std::views::join);
    };
    return each(std::views::enumerate(passes_of(section.plan)), [&](const auto& row) {
        const auto& [index, pass] = row;
        zeroed(static_cast<std::size_t>(index));
        return pass_of(section, pass).transform([&](Step step) { steps.push_back(std::move(step)); });
    }).transform([&] {
          steps.append_range(section.after);
      }).transform_error([&](Failure failure) { return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, section.index); });
}

auto Executor::Lowering::pass_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Step, Failure> {
    constexpr auto listed = [](const char* const* _Nullable names, std::size_t count) static {
        return viewed(names, count) | std::views::transform([](const char* name) static { return std::string{name}; }) | std::ranges::to<std::vector>();
    };
    const auto arguments = viewed(stated.arguments, stated.argument_count);
    const auto resource_of = [&](std::uint32_t place) { return place != 0U ? section.placed[place - 1U] : Placed{}; };
    auto records = arguments | std::views::filter([](const scheduling_argument& argument) static {
        return argument.kind == scheduling_argument_kind_record && argument.stage == scheduling_stage_main;
    }) | std::views::transform([](const scheduling_argument& argument) static {
        return std::pair{argument.slot, viewed(static_cast<const std::byte*>(argument.bytes), argument.size) | std::ranges::to<std::vector>()};
    }) | std::ranges::to<std::map>();
    Pass pass{
        .kernel =
            {.name = stated.function,
                .constants = viewed(stated.constants, stated.constant_count) | std::views::transform([](const scheduling_constant& constant) static {
                    return Constant{.index = constant.index, .value = constant.value, .type = static_cast<MTLDataType>(constant.type)};
                }) | std::ranges::to<std::vector>(),
                .reachable = listed(stated.linked, stated.linked_count),
                .chain = borrowed(stated.chain).transform([&](const scheduling_chain& chain) {
                    return Chain{
                        .name = chain.name,
                        .steps = listed(chain.steps, chain.step_count) | std::views::transform([](const std::string& step) static { return Function{.name = step}; }) | std::ranges::to<std::vector>(),
                        .advance = chain.advance != nullptr ? chain.advance : "",
                        .inputs = chain.inputs
                    };
                }),
                .library = section.operation.library},
        .origin = MTLSizeMake(stated.origin[0], stated.origin[1], stated.origin[2]),
        .reached = section.operation.reached,
        .weight = stated.weight > 0.0F ? static_cast<double>(stated.weight) : 1.0,
        .partition = static_cast<Axes>(stated.cut)
    };
    const auto image = [&](const scheduling_argument& argument) {
        return part_of(static_cast<id<MTLTexture>>(resource_of(argument.resource).resource), argument).transform([&](id<MTLTexture> _Nullable part) {
            pass.textures.resize(std::max(pass.textures.size(), argument.slot + 1UZ));
            pass.textures[argument.slot] = part;
        });
    };
    const auto memory = [&](const scheduling_argument& argument) -> std::expected<void, Failure> {
        const auto [resource, offset] = resource_of(argument.resource);
        std::ranges::for_each(filled(static_cast<id<MTLBuffer>>(resource)),
            [&](id<MTLBuffer> held) { pass.arguments.push_back({.slot = argument.slot, .value = Range{.buffer = held, .offset = offset + argument.offset}}); });
        return {};
    };
    const auto handle = [&](const scheduling_argument& argument) {
        const auto record = records.find(argument.slot);
        const bool holds = record != records.end() && argument.offset <= record->second.size() && record->second.size() - argument.offset >= sizeof(MTLResourceID);
        return valid({{.holds = holds, .reason = "a handle lies outside the record at its slot"}})
            .and_then([&] { return part_of(static_cast<id<MTLTexture>>(resource_of(argument.resource).resource), argument); })
            .transform([&](id<MTLTexture> _Nullable part) {
                const auto named = part != nil ? part.gpuResourceID : MTLResourceID{};
                std::ranges::copy(std::as_bytes(std::span{&named, 1UZ}), record->second.begin() + static_cast<std::ptrdiff_t>(argument.offset));
                std::ranges::for_each(filled(part), [&](id<MTLTexture> reached) { (argument.access == scheduling_access_read ? pass.reached : pass.written).push_back(reached); });
            });
    };
    const auto bind = [&](const scheduling_argument& argument) -> std::expected<void, Failure> {
        switch (argument.kind) {
        case scheduling_argument_kind_texture:
            return image(argument);
        case scheduling_argument_kind_buffer:
            return memory(argument);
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
    const auto spread = [&] -> std::expected<void, Failure> {
        const auto& [x, y, z] = stated.grid;
        const auto& [across, down, deep] = stated.group;
        const auto whole = across != 0U ? std::optional{MTLSizeMake(across, std::max(down, 1U), std::max(deep, 1U))} : std::nullopt;
        const auto counted = resource_of(stated.counted);
        pass.group = whole;
        pass.grid = MTLSizeMake(x, y, z);
        pass.counted =
            counted.resource != nil
                ? std::optional{Counted_grid{
                      .arguments = {.buffer = static_cast<id<MTLBuffer>>(counted.resource), .offset = counted.offset + stated.counted_offset}, .groups = stated.unit != scheduling_unit_threads
                  }}
                : std::nullopt;
        const auto grouped = [&] {
            return queue_.pipeline(pass.kernel).and_then([&](id<MTLComputePipelineState> state) {
                const auto fixed = state.requiredThreadsPerThreadgroup;
                const auto natural = fixed.width != 0U ? std::optional{fixed} : whole;
                pass.group = stated.unit == scheduling_unit_simdgroups ? std::optional{MTLSizeMake(state.threadExecutionWidth, 1U, 1U)} : natural;
                return valid({{.holds = pass.group.has_value(), .reason = "a pass counts groups whose size neither it nor its kernel states"}}).transform([&] {
                    pass.grid = MTLSizeMake(x * pass.group->width, y * pass.group->height, z * pass.group->depth);
                });
            });
        };
        return stated.unit == scheduling_unit_threads ? std::expected<void, Failure>{} : grouped();
    };
    return valid({{.holds = stated.draw == nullptr, .reason = "a plan that draws needs a render pass"}}).and_then([&] { return each(arguments, bind); }).and_then(spread).transform([&] -> Step {
        pass.arguments.append_range(records | std::views::transform([](auto& row) static { return Argument{.slot = row.first, .value = std::move(row.second)}; }));
        return std::move(pass);
    });
}

// --- [EXECUTION]

Executor::Executor(std::shared_ptr<Queue> queue, std::uint64_t prepared_limit)
    : queue_{std::move(queue)}, cache_{std::make_shared<Cache>(prepared_limit != 0U ? prepared_limit : queue_->device().recommendedMaxWorkingSetSize / prepared_share)} {}

auto Executor::lowered(std::span<const Operation> operations, bool ahead) const -> std::expected<std::shared_ptr<Lowering>, Failure> {
    const auto lowering = std::make_shared<Lowering>(*queue_, cache_, ahead);
    return each(std::views::enumerate(operations), [&](const auto& row) {
        const auto& [index, operation] = row;
        return lowering->state(operation, static_cast<std::size_t>(index));
    }).and_then([&] {
          return lowering->share();
      }).transform([&] { return lowering; });
}

namespace {

auto predicted(const Queue& queue, std::span<const Step> steps) -> std::expected<double, Failure> {
    const auto assumed = [](const Step& step) static {
        const auto* const pass = std::get_if<Pass>(&step);
        const auto threads =
            borrowed(pass).transform([](const Pass& stated) static { return static_cast<double>(stated.grid.width * stated.grid.height) * static_cast<double>(stated.grid.depth) * stated.weight; });
        return threads.value_or(0.0) * unmeasured_seconds;
    };
    return queue.demand(steps).transform(
        [&](const Demand& demand) { return demand.unmeasured == 0U ? demand.seconds : std::max(demand.seconds, std::ranges::fold_left(steps | std::views::transform(assumed), 0.0, std::plus{})); });
}

}

namespace {

struct Recorded {
    NSMutableArray<id<NSObject>>* objects{[NSMutableArray new]};
    id<MTLBuffer> _Nullable mark{};
    std::function<void(bool)> retire{[](bool) static {}};
    bool ended{};

    auto proved(const Memory& memory, bool wanted, std::vector<Step> steps) -> std::expected<std::vector<Step>, Failure> {
        const auto place = [&](id<MTLBuffer> made) {
            *static_cast<std::uint32_t*>(made.contents) = 0U;
            mark = made;
            steps.push_back(Fill{.range = {.buffer = made}, .value = 1U});
        };
        return (wanted ? buffer(memory, sizeof(std::uint32_t), MTLResourceStorageModeShared).transform(place) : std::expected<void, Failure>{}).transform([&] { return std::move(steps); });
    }

    ~Recorded() { retire(ended || (mark != nil && *static_cast<const std::uint32_t*>(mark.contents) != 0U)); }
};

}

auto Executor::prepare(std::span<const Operation> operations) const -> std::expected<double, Failure> {
    return lowered(operations, true).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        const auto made = [&] {
            return lowering->steps(true).and_then(
                [&](const std::vector<Step>& steps) { return steps.empty() ? std::expected<void, Failure>{} : queue_->submit([&](Schedule& schedule) { return schedule.run(steps); }); });
        };
        const auto compiled = [&] {
            return lowering->steps(false).and_then([&](const std::vector<Step>& steps) {
                const auto kernels = steps | std::views::transform([](const Step& step) static {
                    return borrowed(std::get_if<Pass>(&step)).transform(&Pass::kernel);
                }) | std::views::join | std::ranges::to<std::vector>();
                return queue_->prepare(kernels).and_then([&] { return predicted(*queue_, steps); });
            });
        };
        const auto done = made();
        lowering->retire(done.has_value());
        return done.and_then(compiled);
    });
}

auto Executor::run(std::span<const Operation> operations, const Submission& submission) const -> std::expected<void, Failure> {
    return lowered(operations, false).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        return lowering->steps()
            .and_then([&](const std::vector<Step>& steps) { return queue_->submit([&](Schedule& schedule) { return schedule.run(steps); }, submission); })
            .transform([&] {
                lowering->commit();
                lowering->retire(true);
            })
            .transform_error([&](Failure failure) {
                lowering->abandon();
                std::ranges::for_each(std::views::repeat(false, failure.cause == Cause::timed_out ? 0 : 1), [&](bool proven) { lowering->retire(proven); });
                return failure;
            });
    });
}

auto Executor::run(std::span<const Operation> operations, Schedule& schedule) const -> std::expected<std::shared_ptr<const void>, Failure> {
    return lowered(operations, false).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        const auto recorded = std::make_shared<Recorded>();
        recorded->retire = [lowering](bool proven) { lowering->retire(proven); };
        return lowering->steps()
            .and_then([&](std::vector<Step> steps) { return recorded->proved(queue_->memory(), lowering->prepares(), std::move(steps)); })
            .and_then([&](const std::vector<Step>& steps) { return schedule.run(steps); })
            .transform([&] {
                lowering->commit();
                return std::shared_ptr<const void>{recorded};
            })
            .transform_error([&](Failure failure) {
                lowering->abandon();
                return failure;
            });
    });
}

auto Executor::record(std::span<const Operation> operations, scheduling_commands& commands, id<NSObject> _Nullable __strong& retained) const -> std::expected<void, Failure> {
    const auto limit = commands.longest > 0.0 ? commands.longest : static_cast<double>(scheduling_pace_most.command);
    const auto recorded = std::make_shared<Recorded>();
    id<NSObject> current = commands.current;
    const bool latest = [current conformsToProtocol:@protocol(MTL4CommandBuffer)] || [current conformsToProtocol:@protocol(MTL4ComputeCommandEncoder)];
    const auto hold = [&]->id<NSObject> _Nullable {
        const auto held = [&] {
            return static_cast<id<NSObject>>([^{
                static_cast<void>(recorded);
            } copy]);
        };
        const auto released = [&] {
            [static_cast<id<MTLCommandBuffer>>(current) addCompletedHandler:^(id<MTLCommandBuffer> buffer) {
                recorded->ended = buffer.status == MTLCommandBufferStatusCompleted;
            }];
            return static_cast<id<NSObject>>(nil);
        };
        return [current conformsToProtocol:@protocol(MTLCommandBuffer)] ? released() : held();
    };
    const auto encode = [&](std::span<const Step> steps) {
        return queue_->encode(steps, current, {.command = static_cast<float>(limit)}).transform([&](id<NSObject> _Nullable kept) {
            std::ranges::for_each(filled(kept), [&](id<NSObject> object) { [recorded->objects addObject:object]; });
        });
    };
    const auto renew = [&](double seconds) -> std::expected<void, Failure> {
        retained = hold();
        const id<NSObject> lent = (__bridge id<NSObject>)commands.next(commands.context, seconds);
        current = lent != nil ? lent : current;
        commands.current = current;
        return lent != nil ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller lent no further command buffer");
    };
    const auto write = [&](std::span<const Step> steps) {
        std::size_t first{};
        commands.seconds = 0.0;
        return each(std::views::indices(steps.size()), [&](std::size_t index) {
            return predicted(*queue_, steps.subspan(index, 1U)).and_then([&](double seconds) {
                const bool full = commands.next != nullptr && index > first && commands.seconds + seconds > limit;
                const auto cut = [&] { return encode(steps.subspan(std::exchange(first, index), index - first)).and_then([&] { return renew(std::exchange(commands.seconds, 0.0)); }); };
                return (full ? cut() : std::expected<void, Failure>{}).transform([&] { commands.seconds += seconds; });
            });
        }).and_then([&] { return encode(steps.subspan(first)); });
    };
    return lowered(operations, false).and_then([&](const std::shared_ptr<Lowering>& lowering) {
        const auto marked = [&](std::vector<Step> steps) { return recorded->proved(queue_->memory(), lowering->prepares() && latest, std::move(steps)); };
        recorded->retire = [lowering](bool proven) { lowering->retire(proven); };
        return lowering->steps()
            .and_then(marked)
            .and_then(write)
            .transform([&] {
                lowering->commit();
                retained = hold();
            })
            .transform_error([&](Failure failure) {
                lowering->abandon();
                return failure;
            });
    });
}

}

#pragma clang assume_nonnull end
