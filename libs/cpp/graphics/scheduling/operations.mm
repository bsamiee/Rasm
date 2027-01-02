#include <algorithm>
#include <bit>
#include <cmath>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <list>
#include <map>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <utility>
#include <variant>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#ifdef __OBJC__
#include "graphics/shading/pixel_format.h"
#endif

#include "errors.hxx"
#include "objects.hxx"
#include "pace.h"
#include "plan.h"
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

constexpr MTLTextureUsage every_usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget | MTLTextureUsageShaderAtomic;

// --- [TYPES] ---------------------------------------------------------------------------

struct Use {
    std::optional<std::size_t> first{};
    std::size_t last{};
    MTLTextureUsage usage{};
    bool written{};
    bool consumes{};
};

struct Placed {
    id<MTLResource> _Nullable resource{};
    std::size_t offset{};
};

struct Made {
    std::uint32_t role;
    id<MTLResource> resource;
};

struct Source {
#ifdef __OBJC__
    __weak id<NSObject> _Nullable object;

    auto address() const -> std::uintptr_t { return std::bit_cast<std::uintptr_t>((__bridge const void*)object); }
#else
    id<NSObject> _Nullable object;

    auto address() const -> std::uintptr_t { return std::bit_cast<std::uintptr_t>(object.object().get()); }
#endif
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

struct Handed {
    std::reference_wrapper<Bound> bound;
    id<MTLResource> _Nullable resource{};
};

struct Need {
    scheduling_resource content;
    MTLTextureUsage usage{};
    Lifetime alive;
    std::vector<std::reference_wrapper<Placed>> places{};
    bool filled{};
};

}

class Queue::Cache {
public:
    struct Entry {
        std::optional<std::uint64_t> key;
        std::uint64_t bytes;
        std::variant<std::shared_ptr<const std::vector<Made>>, Transients> value;
        std::vector<Source> sources{};

        auto prepared() const -> std::optional<std::uint64_t> { return data::outcomes::alternative<Transients>(value) ? std::nullopt : key; }

        auto made() const -> std::shared_ptr<const std::vector<Made>> { return data::outcomes::alternative<std::shared_ptr<const std::vector<Made>>>(value).value_or(nullptr); }
    };

    Cache(const Memory& memory, std::uint64_t limit)
        : limit_{limit}, registration_{memory, {.context = this, .release = [](void* context) static noexcept { static_cast<Cache*>(context)->clear(); }}} {}

    auto keeps() const -> bool { return limit_ > 0U; }

    auto exchange_plans(std::vector<std::vector<std::byte>>& plans) -> void {
        const std::unique_lock held{lock_};
        plans_.swap(plans);
    }

    auto find(std::uint64_t key) -> std::shared_ptr<const std::vector<Made>> {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find(entries_, std::optional{key}, &Entry::prepared);
        const auto renew = [&] {
            entries_.splice(entries_.begin(), entries_, found);
            return found->made();
        };
        return found != entries_.end() && !std::ranges::contains(found->sources, std::uintptr_t{}, &Source::address) ? renew() : nullptr;
    }

    auto take(std::uint64_t key, std::list<Entry>& lease) -> std::optional<Transients&> {
        const std::unique_lock held{lock_};
        const auto found = std::ranges::find_if(entries_, [key](const Entry& entry) { return entry.key == key && data::outcomes::alternative<Transients>(entry.value); });
        const auto taken = [&] {
            bytes_ -= found->bytes;
            lease.splice(lease.end(), entries_, found);
            return data::outcomes::alternative<Transients>(found->value);
        };
        return found != entries_.end() ? taken() : std::nullopt;
    }

    auto keep(std::list<Entry>& lease) -> void {
        const auto added = std::ranges::fold_left(lease | std::views::transform(&Entry::bytes), std::uint64_t{}, std::plus{});
        std::list<Entry> displaced;
        const std::unique_lock held{lock_};
        std::ranges::for_each(lease | std::views::transform(&Entry::prepared) | std::views::join, [&](std::uint64_t key) {
            const auto previous = std::ranges::find(entries_, std::optional{key}, &Entry::prepared);
            std::ranges::for_each(borrowed(previous, entries_.end()), [&](const Entry& old) {
                bytes_ -= old.bytes;
                displaced.splice(displaced.end(), entries_, previous);
            });
        });
        entries_.splice(entries_.begin(), lease);
        const auto [first, bytes] = data::outcomes::iterate(std::pair{entries_.end(), bytes_ + added}, [&](const auto& state) {
            const auto& [last, total] = state;
            const auto drop = [&] {
                const auto item = std::ranges::prev(last);
                return std::optional{std::pair{item, total - item->bytes}};
            };
            return total > limit_ ? drop() : std::nullopt;
        });
        bytes_ = bytes;
        lease.splice(lease.begin(), entries_, first, entries_.end());
    }

private:
    auto clear() noexcept -> void {
        std::list<Entry> entries;
        std::vector<std::vector<std::byte>> plans;
        const std::unique_lock held{lock_};
        bytes_ = 0U;
        entries.swap(entries_);
        plans.swap(plans_);
    }

    std::uint64_t limit_;
    std::mutex lock_{};
    std::uint64_t bytes_{};
    std::list<Entry> entries_{};
    std::vector<std::vector<std::byte>> plans_{};
    Memory::Registration registration_;
};

class Queue::Lowering {
    struct Lease {
        std::shared_ptr<Cache> cache;
        std::list<Cache::Entry> entries{};
        std::optional<id<MTLBuffer> _Nullable> mark{};

        explicit Lease(std::shared_ptr<Cache> owner)
            : cache{std::move(owner)} {}

        Lease(Lease&&) = delete;

        ~Lease() {
            std::ranges::for_each(mark, [this](id<MTLBuffer> _Nullable buffer) {
                const bool written = borrowed(static_cast<const std::uint32_t*>(buffer.contents)).value_or(0U) != 0U;
                buffer == nil || written ? retire(written) : entries.clear();
            });
        }

        auto retire(bool proven) -> void {
            std::erase_if(entries, [proven](const Cache::Entry& entry) { return !entry.key || (!proven && entry.prepared()); });
            cache->keep(entries);
            entries.clear();
        }
    };

public:
    Lowering(const Queue& queue, bool ahead, bool lent)
        : memory_{queue.memory()}, lease_{std::make_shared<Lease>(queue.cache_)}, ahead_{ahead}, lent_{lent} {
        lease_->cache->exchange_plans(plans_);
    }

    Lowering(Lowering&&) = delete;

    ~Lowering() { lease_->cache->exchange_plans(plans_); }

    auto lower(std::span<const Operation> operations) -> std::expected<void, Failure> {
        return each(std::views::enumerate(operations), [&](const auto& row) {
            const auto& [index, operation] = row;
            return state(operation, static_cast<std::size_t>(index));
        }).and_then([&] { return share(); });
    }

    auto state(const Operation& operation, std::size_t index) -> std::expected<void, Failure>;
    auto share() -> std::expected<void, Failure>;

    auto steps(bool watched = false) -> std::expected<std::vector<Step>, Failure> {
        auto stated = std::move(mappings_);
        stated.reserve(stated.size() + passes_ + std::size_t{watched});
        Pass_targets open{};
        return each(sections_ | std::views::filter([this](const Section& section) { return !ahead_ || section.prepares; }), [&](const Section& section) {
            return entered(section, stated, open);
        }).transform([&] {
            std::ranges::fill(stated | std::views::transform(&Step::plan), lease_);
            return std::move(stated);
        });
    }

    auto record(bool marked) -> std::expected<std::vector<Step>, Failure> {
        const bool watched = marked && lease_->cache->keeps();
        return steps(watched).and_then([&](std::vector<Step> stated) {
            const auto commit = [&](id<MTLBuffer> _Nullable mark) {
                lease_->mark.emplace(mark);
                std::ranges::for_each(streams_, [](auto& row) static { row.first->resume(std::move(row.second)); });
                std::ranges::for_each(handed_, [](const Handed& made) static { made.bound.get().resource = made.resource; });
                return std::move(stated);
            };
            const auto watch = [&](id<MTLBuffer> mark) {
                std::ranges::fill(borrowed(static_cast<std::uint32_t*>(mark.contents)), 0U);
                stated.emplace_back(Fill{.range = {.buffer = mark}, .value = 1U}).plan = lease_;
                return commit(mark);
            };
            return watched ? buffer(memory_, sizeof(std::uint32_t), MTLResourceStorageModeShared).transform(watch) : std::expected<std::vector<Step>, Failure>{commit(nil)};
        });
    }

    auto timed(const Queue& queue, const Submission& trial = {}) const -> std::expected<double, Failure>;

    auto run(const Queue& queue, const Submission& submission) -> std::expected<void, Failure> {
        const Submission trial{.pace = submission.pace, .retained = submission.retained, .cancelled = submission.cancelled, .memory = submission.memory};
        return timed(queue, trial)
            .and_then([&](double) { return record(false); })
            .and_then([&](const std::vector<Step>& steps) { return queue.perform([&](Schedule& schedule) { return schedule.run(steps); }, submission); })
            .transform([&] { lease_->retire(true); });
    }

    auto prepare(const Queue& queue) -> std::expected<double, Failure> {
        return steps()
            .and_then([&](const std::vector<Step>& made) { return made.empty() ? std::expected<void, Failure>{} : queue.submit([&](Schedule& schedule) { return schedule.run(made); }); })
            .and_then([&] {
                lease_->retire(true);
                return timed(queue);
            });
    }

private:
    auto planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t& kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure>;
    auto placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::span<const Made> made, std::uint64_t kept = 0U)
        -> std::expected<void, Failure>;
    auto supplied(const Operation& operation, const scheduling_resource& content, const Use& use) -> std::expected<Placed, Failure>;
    auto prepared(const Operation& operation, std::size_t index, std::span<const scheduling_resource> resources, const Preparation& group, std::span<Placed> sets) -> std::expected<void, Failure>;
    auto advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
        -> std::expected<Placed, Failure>;
    auto serve(Section& section) -> std::expected<void, Failure>;
    auto entered(const Section& section, std::vector<Step>& steps, Pass_targets& open) const -> std::expected<void, Failure>;
    auto step_of(const Section& section, const scheduling_pass& stated) const -> std::expected<Step, Failure>;
    auto drawing_of(const Section& section, const scheduling_pass& stated, const scheduling_draw& drawn, Pass&& pass) const -> std::expected<Step, Failure>;
    auto timed(const Queue& queue, const Submission& trial, const Section& section, std::size_t index) const -> std::expected<double, Failure>;
    auto sparse(const scheduling_resource& content, MTLTextureUsage usage) -> std::expected<id<MTLResource>, Failure>;
    auto lasting(const Operation& operation, const scheduling_resource& content, MTLTextureUsage usage) const -> std::expected<id<MTLResource>, Failure>;

    auto publish(Bound& into, id<MTLResource> resource) -> void {
        auto& destination = into.passed != 0U ? kept_[into.passed] : handed_.emplace_back(into).resource;
        destination = std::move(resource);
    }

    static auto bound(const Operation& operation, std::uint32_t role) -> std::optional<Bound&> { return data::outcomes::at(operation.resources, role); }

    static auto format_of(const Operation& operation, const scheduling_resource& content) -> scheduling_format;

    static auto lost(const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs) -> std::uint64_t;
    static auto served(const Operation& operation, const scheduling_plan& plan, const scheduling_resource& content) -> std::optional<Bound&>;

    static auto shared(const Section& section, const scheduling_resource& content) -> std::optional<std::uint32_t> {
        const auto given = content.source == scheduling_source_caller ? bound(section.operation, content.role) : served(section.operation, section.plan, content);
        const auto number = given.transform(&Bound::passed).value_or(0U);
        const bool alone = content.source == scheduling_source_scratch || (content.source == scheduling_source_next && section.operation.get().stream == nullptr);
        return alone || number != 0U ? std::optional{number} : std::nullopt;
    }

    Memory memory_;
    std::vector<Step> mappings_{};
    std::shared_ptr<Lease> lease_;
    std::vector<std::vector<std::byte>> plans_{};
    std::size_t used_{};
    std::vector<Section> sections_{};
    std::map<std::uint64_t, std::shared_ptr<const std::vector<Made>>> undated_{};
    std::map<Stream*, std::vector<Stream::Pair>> streams_{};
    std::map<std::uint32_t, id<MTLResource>> kept_{};
    std::vector<Handed> handed_{};
    std::size_t passes_{};
    bool ahead_;
    bool lent_;
};

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [PLAN_QUERIES]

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

auto usage_of(const Reference& item) -> MTLTextureUsage {
    switch (item.kind) {
    case Reference::Kind::argument:
        return usage_of(item.access);
    case Reference::Kind::target:
        return MTLTextureUsageRenderTarget;
    case Reference::Kind::counter:
        return MTLTextureUsageUnknown;
    }
}

auto uses_of(const scheduling_plan& plan) -> std::vector<Use> {
    std::vector<Use> uses(plan.resource_count);
    std::ranges::for_each(std::views::enumerate(passes_of(plan)), [&](const auto& row) {
        const auto& [at, pass] = row;
        const auto index = static_cast<std::size_t>(at);
        std::ranges::for_each(references_of(pass), [&](const Reference& item) {
            auto& use = uses[item.resource - 1U];
            const auto first = use.first.value_or(index);
            use = {
                .first = first,
                .last = index,
                .usage = use.usage | usage_of(item),
                .written = use.written || item.writes(),
                .consumes = use.consumes || (index == first && item.access != scheduling_access_written)
            };
        });
    });
    return uses;
}

auto complete(const scheduling_plan& plan) -> bool {
    const auto resources = resources_of(plan);
    const auto covered = [](const scheduling_resource& content) static {
        const auto boxes = borrowed(content.regions, content.region_count);
        return boxes.size() == content.region_count && (boxes.empty() || content.kind == scheduling_resource_kind_volume) && std::ranges::all_of(boxes, [&](const scheduling_region& box) {
            return std::ranges::all_of(std::views::zip(box.origin, box.extent, content.extent), [](const auto& axis) static {
                const auto& [first, length, side] = axis;
                return length != 0U && length <= side && first <= side - length;
            });
        });
    };
    const auto in_range = [&](const scheduling_pass& pass) {
        const auto arguments = borrowed(pass.arguments, pass.argument_count);
        const auto bound = [&](const scheduling_argument& argument) {
            const bool record = argument.kind == scheduling_argument_kind_record;
            const bool buffer = argument.kind == scheduling_argument_kind_buffer;
            const auto matches = [&] {
                const auto& resource = resources[argument.resource - 1U];
                return (resource.kind == scheduling_resource_kind_buffer) == buffer && (!buffer || argument.offset == 0U || argument.offset < resource.bytes);
            };
            return (!record || argument.size == 0U || argument.bytes != nullptr) && (argument.resource == 0U || matches());
        };
        const auto targets = [&](const scheduling_draw& draw) {
            const auto available = [&](const scheduling_target& target) { return target.resource != 0U && resources[target.resource - 1U].kind != scheduling_resource_kind_buffer; };
            const auto colors = borrowed(draw.targets, draw.target_count);
            return colors.size() == draw.target_count && std::ranges::all_of(colors, available) && std::ranges::all_of(borrowed(draw.depth), available);
        };
        const auto counted = [&](const scheduling_resource& content) {
            return content.kind == scheduling_resource_kind_buffer && pass.counted_offset <= content.bytes && sizeof(pass.grid) <= content.bytes - pass.counted_offset;
        };
        return arguments.size() == pass.argument_count && std::ranges::all_of(references_of(pass), [&](const Reference& item) { return item.resource <= resources.size(); })
               && std::ranges::all_of(arguments, bound) && std::ranges::all_of(borrowed(pass.draw), targets) && (pass.counted == 0U || counted(resources[pass.counted - 1U]));
    };
    return resources.size() == plan.resource_count && passes_of(plan).size() == plan.pass_count && std::ranges::all_of(passes_of(plan), in_range) && std::ranges::all_of(resources, covered)
           && std::ranges::all_of(preparations_of(resources), [](const Preparation& group) static { return borrowed(group.child).transform(complete).value_or(false); });
}

auto inputs_of(const scheduling_plan& plan, auto& visit) -> void {
    const auto resources = resources_of(plan);
    const auto uses = uses_of(plan);
    const auto consumed = [&](std::size_t place) { return resources[place].source == scheduling_source_caller && uses[place].consumes; };
    std::ranges::for_each(std::views::indices(resources.size()) | std::views::filter(consumed), [&](std::size_t place) { visit(resources[place]); });
    std::ranges::for_each(preparations_of(resources), [&](const Preparation& group) { inputs_of(*group.child, visit); });
}

// --- [CONTENT]

auto shape_of(const scheduling_resource& content, MTLTextureUsage usage) -> Shape {
    const auto& [width, height, depth] = content.extent;
    const bool layered = content.kind == scheduling_resource_kind_planes;
    const bool solid = content.kind == scheduling_resource_kind_volume;
#ifdef __OBJC__
    const bool atomic = (usage & MTLTextureUsageShaderAtomic) != 0U && imaging_pixel_format_layout(static_cast<MTLPixelFormat>(content.format), MTLBlitOptionNone).supports_atomics;
#else
    const bool atomic = content.format == scheduling_format_r32_uint || content.format == scheduling_format_rg32_uint;
#endif
    return {
        .format = static_cast<MTLPixelFormat>(content.format),
        .extent = {.width = width, .height = height, .depth = solid ? depth : 1U},
        .levels = std::max(content.levels, 1U),
        .slices = layered ? depth : 0U,
        .usage = atomic ? usage : usage & ~MTLTextureUsageShaderAtomic,
        .type = solid     ? MTLTextureType3D
                : layered ? MTLTextureType2DArray
                          : MTLTextureType2D
    };
}

auto described(Digest held, const scheduling_resource& content) -> Digest {
    const auto& [width, height, depth] = content.extent;
    return held.add(content.kind).add(content.format).add(width).add(height).add(depth).add(content.levels).add(content.bytes);
}

auto is_buffer(const scheduling_resource& content) -> bool { return content.kind == scheduling_resource_kind_buffer; }

auto alike(const Stream::Pair& pair, const scheduling_resource& content) -> bool {
    const auto pictured = [&](id<MTLTexture> held) {
        const auto stated = shape_of(content, MTLTextureUsageUnknown);
        const auto type = held.textureType == MTLTextureType3D || held.textureType == MTLTextureType2DArray ? held.textureType : MTLTextureType2D;
        return type == stated.type && (content.format == scheduling_format_any || held.pixelFormat == stated.format) && std::max(held.mipmapLevelCount, 1UZ) == stated.levels
               && (stated.extent.width == 0U || (held.width == stated.extent.width && held.height == stated.extent.height && std::max(held.depth, held.arrayLength) == content.extent[2]));
    };
    return pair.bytes == content.bytes
           && (is_buffer(content) ? buffer_of(pair.held) != nil && content.format == scheduling_format_any && content.extent[0] == 0U && content.levels <= 1U
                                  : filled(texture_of(pair.held)).transform(pictured).value_or(false));
}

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

auto selected_format(scheduling_format stated, MTLPixelFormat texture, scheduling_format fallback) -> scheduling_format {
    const auto code = stated != scheduling_format_any ? std::to_underlying(stated) : texture != MTLPixelFormatInvalid ? std::to_underlying(texture) : std::to_underlying(fallback);
    return static_cast<scheduling_format>(code);
}

auto concrete(scheduling_resource content, const Bound& given, const scheduling_request& request) -> scheduling_resource {
    const auto picture = texture_of(given.resource);
    const auto stored = buffer_of(given.resource);
    const auto kept = [](auto stated, std::unsigned_integral auto held, auto other) { return stated != 0U ? stated : held != 0U ? static_cast<decltype(stated)>(held) : other; };
    content.format = selected_format(content.format, picture.pixelFormat, given.format);
    content.format = content.format != scheduling_format_any ? content.format : scheduling_format_rgba16_float;
    content.extent[0] = kept(content.extent[0], picture.width, request.width);
    content.extent[1] = kept(content.extent[1], picture.height, request.height);
    content.extent[2] = kept(content.extent[2], std::max(picture.depth, picture.arrayLength), 1U);
    content.bytes = std::max<std::uint64_t>({content.bytes, stored.length, minimum_buffer_length});
    return content;
}

// --- [ARGUMENTS]

auto kernel_of(const Section& section, const scheduling_pass& stated) -> Kernel {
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
        .reachable = borrowed(stated.linked, stated.linked_count) | std::ranges::to<std::vector<std::string>>(),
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

auto size_of(std::span<const std::uint32_t, 3> sides) -> MTLSize { return {.width = sides[0], .height = sides[1], .depth = sides[2]}; }

auto bound_at(const Section& section, const scheduling_pass& stated, scheduling_stage stage, Pass& pass, auto& into) -> std::expected<void, Failure> {
    const auto arguments = borrowed(stated.arguments, stated.argument_count);
    const auto selected = std::views::filter([stage](const scheduling_argument& argument) { return argument.stage == stage; });
    auto records = arguments | selected | std::views::filter([](const scheduling_argument& argument) static {
        return argument.kind == scheduling_argument_kind_record;
    }) | std::views::transform([](const scheduling_argument& argument) static {
        return std::pair{argument.slot, borrowed(static_cast<const std::byte*>(argument.bytes), argument.size) | std::ranges::to<std::vector>()};
    }) | std::ranges::to<std::map>();
    const auto picture = [&](const scheduling_argument& argument) { return part_of(static_cast<id<MTLTexture>>(place_of(section, argument.resource).resource), argument); };
    const auto handle = [&](const scheduling_argument& argument) {
        const auto record = records.find(argument.slot);
        const bool holds = record != records.end() && argument.offset <= record->second.size() && record->second.size() - argument.offset >= sizeof(MTLResourceID);
        return valid({{.holds = holds, .reason = "a handle lies outside the record at its slot"}}).and_then([&] { return picture(argument); }).transform([&](id<MTLTexture> _Nullable part) {
            const auto named = part != nil ? part.gpuResourceID : MTLResourceID{};
            std::ranges::copy(std::as_bytes(std::span{&named, 1UZ}), record->second.begin() + static_cast<std::ptrdiff_t>(argument.offset));
            std::ranges::for_each(filled(part), [&](id<MTLTexture> held) { (argument.access == scheduling_access_read ? pass.reached : pass.written).emplace_back(held); });
        });
    };
    const auto bind = [&](const scheduling_argument& argument) -> std::expected<void, Failure> {
        switch (argument.kind) {
        case scheduling_argument_kind_texture:
            return picture(argument).transform([&](id<MTLTexture> _Nullable part) {
                into.textures.resize(std::max(into.textures.size(), argument.slot + 1UZ));
                into.textures[argument.slot] = std::move(part);
            });
        case scheduling_argument_kind_buffer: {
            const auto [resource, offset] = place_of(section, argument.resource);
            std::ranges::for_each(filled(static_cast<id<MTLBuffer>>(resource)),
                [&](id<MTLBuffer> held) { into.arguments.push_back({.slot = argument.slot, .value = Range{.buffer = held, .offset = offset + argument.offset}}); });
            return {};
        }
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
    return each(arguments | selected, bind).transform([&] {
        into.arguments.append_range(records | std::views::transform([](auto& row) static { return Argument{.slot = row.first, .value = std::move(row.second)}; }));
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

// --- [PLANS]

auto Queue::Lowering::state(const Operation& operation, std::size_t index) -> std::expected<void, Failure> {
    undated_.clear();
    const auto pairs = operation.stream != nullptr ? streams_.try_emplace(operation.stream, operation.stream->pairs_).first->second : std::vector<Stream::Pair>{};
    const auto held = role_mask(pairs | std::views::transform(&Stream::Pair::number));
    const auto place = [&](std::uint64_t kept) { return planned(operation, pairs, kept).and_then([&](const scheduling_plan& plan) { return placed(operation, index, plan, pairs, {}, kept); }); };
    return (ahead_ && operation.stream != nullptr ? place(0U).and_then([&] { return place(~std::uint64_t{}); }) : place(held)).transform_error([index](Failure failure) {
        return detailed(std::move(failure), SCHEDULING_ERROR_OPERATION_KEY, index);
    });
}

auto Queue::Lowering::planned(const Operation& operation, const std::vector<Stream::Pair>& pairs, std::uint64_t& kept) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
    const auto known = [&](const scheduling_plan& plan) {
        return valid({{.holds = complete(plan), .reason = "a pass, a sparse region or a prepared resource names what its plan lacks"},
                         {.holds = ahead_ || lost(plan, pairs) == 0U, .reason = "a plan reads a frame its stream does not hold"}})
            .transform([&] { return std::cref(plan); });
    };
    const auto answer = [&](this const auto& self, scheduling_request request, std::vector<std::byte>& storage) -> std::expected<std::reference_wrapper<const scheduling_plan>, Failure> {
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
            return changed != 0U ? self(request, storage) : known(plan_in(storage));
        };
        return needed == 0U                                                  ? refused(refusal)
               : needed > storage.size() || needed < sizeof(scheduling_plan) ? failure(Cause::invalid, "a planner did not fit its plan in the size it requested")
                                                                             : stated();
    };
    const auto asked = [&] {
        auto request = operation.request;
        request.kept = kept;
        const auto slot = used_++;
        return answer(request, slot < plans_.size() ? plans_[slot] : plans_.emplace_back());
    };
    return operation.planner != nullptr ? asked() : known(*static_cast<const scheduling_plan*>(operation.record));
}

auto Queue::Lowering::placed(const Operation& operation, std::size_t index, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, std::span<const Made> made, std::uint64_t kept)
    -> std::expected<void, Failure> {
    auto uses = uses_of(plan);
    const auto resources = resources_of(plan);
    std::vector<Placed> sets(resources.size());
    const auto prepare = [&](const Preparation& group) { return prepared(operation, index, resources, group, sets); };
    const auto resolved = [&](const auto& row) -> std::expected<Placed, Failure> {
        const auto& [content, use, set] = row;
        const auto scratch = [&] -> std::expected<Placed, Failure> {
            const auto retained = [&] {
                return content.region_count != 0U && use.first ? sparse(content, use.usage).transform([](id<MTLResource> resource) static { return Placed{.resource = resource}; })
                                                               : std::expected<Placed, Failure>{Placed{}};
            };
#ifdef __OBJC__
            const bool local = content.region_count == 0U && content.kind == scheduling_resource_kind_plane && content.levels <= 1U && content.format != scheduling_format_any
                               && use.usage == MTLTextureUsageRenderTarget && !use.consumes && use.first == use.last;
            const auto target = [&] {
                const auto descriptor = describe(shape_of(content, use.usage), MTLResourceStorageModeMemoryless);
                return required<id<MTLTexture>>([memory_.device newTextureWithDescriptor:descriptor], "a pass-local render target", Cause::out_of_memory).transform([](id<MTLTexture> texture) static {
                    return Placed{.resource = texture};
                });
            };
            return local ? target() : retained();
#else
            return retained();
#endif
        };
        const bool blank = ahead_ && made.empty() && content.source != scheduling_source_prepared;
        switch (blank ? scheduling_source_scratch : content.source) {
        case scheduling_source_scratch:
            return blank ? std::expected<Placed, Failure>{Placed{}} : scratch();
        case scheduling_source_caller: {
            const auto output = data::outcomes::find(made, content.role, &Made::role);
            return output ? std::expected<Placed, Failure>{Placed{.resource = output->resource}} : supplied(operation, content, use);
        }
        case scheduling_source_prepared:
            return set;
        case scheduling_source_previous: {
            const auto held = std::ranges::find(pairs, content.pair, &Stream::Pair::number);
            return Placed{.resource = held != pairs.end() ? held->held : nil};
        }
        case scheduling_source_next:
            return advanced(operation, plan, pairs, content, use);
        }
        return failure(Cause::invalid, "a plan states a source outside its enumeration");
    };
    return each(preparations_of(resources), prepare).and_then([&] { return traverse(std::views::zip(resources, uses, sets), resolved); }).and_then([&](std::vector<Placed> places) {
        auto& section = sections_.emplace_back(
            Section{.operation = operation, .index = index, .plan = plan, .uses = std::move(uses), .placed = std::move(places), .first = passes_, .prepares = !made.empty(), .kept = kept});
        passes_ += plan.pass_count;
        return data::outcomes::require(operation.stream == nullptr, [&] { return serve(section); });
    });
}

// --- [RESOURCES]

auto Queue::Lowering::sparse(const scheduling_resource& content, MTLTextureUsage usage) -> std::expected<id<MTLResource>, Failure> {
    const auto shape = shape_of(content, usage | MTLTextureUsageShaderRead);
    return Mapping::open(memory_, shape, borrowed(content.regions, content.region_count)).transform([&](Mapping mapping) -> id<MTLResource> {
        const auto texture = mapping.texture;
        mappings_.emplace_back(std::move(mapping));
        return texture;
    });
}

auto Queue::Lowering::lasting(const Operation& operation, const scheduling_resource& content, MTLTextureUsage usage) const -> std::expected<id<MTLResource>, Failure> {
    return operation.allocate ? operation.allocate(content, shape_of(content, usage | MTLTextureUsageShaderRead)) : allocated(memory_, content, usage);
}

auto Queue::Lowering::lost(const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs) -> std::uint64_t {
    const auto absent = [&](const scheduling_resource& content) {
        return content.source == scheduling_source_previous
               && std::ranges::none_of(pairs, [&](const Stream::Pair& pair) { return pair.number == content.pair && pair.identity == content.identity && alike(pair, content); });
    };
    return role_mask(resources_of(plan) | std::views::filter(absent) | std::views::transform(&scheduling_resource::pair));
}

auto Queue::Lowering::served(const Operation& operation, const scheduling_plan& plan, const scheduling_resource& content) -> std::optional<Bound&> {
    const auto given = content.source == scheduling_source_next && !includes(operation.request.held, content.role) ? bound(operation, content.role) : std::nullopt;
    const auto caller = [&](const scheduling_resource& other) { return other.source == scheduling_source_caller && other.role == content.role; };
    return given && (given->passed != 0U || given->resource != nil || includes(operation.request.wanted, content.role)) && std::ranges::none_of(resources_of(plan), caller) ? given : std::nullopt;
}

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
            publish(*given, resource);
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

auto Queue::Lowering::prepared(const Operation& operation, std::size_t index, std::span<const scheduling_resource> resources, const Preparation& group, std::span<Placed> sets)
    -> std::expected<void, Failure> {
    const auto& stated = *group.child;
    const auto outputs = group.places | std::views::transform([&](std::size_t place) -> const scheduling_resource& { return resources[place]; });
    auto digest = std::ranges::fold_left(
        outputs, Digest{}.add(stated.shape).add(outputs.size()), [](Digest held, const scheduling_resource& output) static { return described(held, output).add(output.identity).add(output.role); });
    std::vector<Source> sources{};
    std::ranges::for_each(filled(operation.library), [&](id<MTLLibrary> library) { sources.push_back({.object = library}); });
    bool dated = operation.reached.empty();
    const auto input = [&](const scheduling_resource& content) {
        const auto read = bound(operation, content.role).value_or(Bound{});
        dated = dated && read.resource != nil && read.passed == 0U && read.version != 0U;
        sources.push_back({.object = read.resource});
        digest = described(digest, content).add(content.role).add(read.offset).add(read.format).add(read.version).add(read.passed);
    };
    inputs_of(stated, input);
    std::ranges::for_each(sources, [&](const Source& source) { digest.add(source.address()); });
    const auto key = digest.value();
    const auto lookup = [&] {
        const auto earlier = data::outcomes::find(lease_->entries, std::optional{key}, &Cache::Entry::prepared);
        return earlier ? earlier->made() : lease_->cache->find(key);
    };
    const auto known = dated ? lookup() : data::outcomes::find(undated_, key).value_or(nullptr);
    const auto compatible = [](const scheduling_resource& content, const Made& made) static {
        return content.role == made.role && fits(made.resource, 0U, content, true) && (is_buffer(content) || texture_of(made.resource).pixelFormat == static_cast<MTLPixelFormat>(content.format));
    };
    const auto bind = [&](std::span<const Made> set) -> std::expected<void, Failure> {
        std::ranges::for_each(std::views::zip(group.places, set), [&](const auto& row) {
            const auto& [place, output] = row;
            sets[place].resource = output.resource;
        });
        return {};
    };
    const auto allocate = [&](const scheduling_resource& content) {
        return allocated(memory_, content, every_usage).transform([&](id<MTLResource> resource) { return Made{.role = content.role, .resource = resource}; });
    };
    const auto blank = [&] { return undated_.try_emplace(key).second ? placed(operation, index, stated, {}, {}) : std::expected<void, Failure>{}; };
    const auto make = [&](std::vector<Made> set) {
        return placed(operation, index, stated, {}, set).and_then([&] {
            const auto sizes = set | std::views::transform([](const Made& output) static { return std::uint64_t{output.resource.allocatedSize}; });
            const auto bytes = std::ranges::fold_left(sizes, std::uint64_t{}, std::plus{});
            const auto made = std::make_shared<const std::vector<Made>>(std::move(set));
            dated ? lease_->entries.push_front({.key = key, .bytes = bytes, .value = made, .sources = std::move(sources)}) : void(undated_.insert_or_assign(key, made));
            return bind(*made);
        });
    };
    return known && std::ranges::equal(outputs, *known, compatible) ? bind(*known) : ahead_ && !dated ? blank() : traverse(outputs, allocate).and_then(make);
}

auto Queue::Lowering::advanced(const Operation& operation, const scheduling_plan& plan, const std::vector<Stream::Pair>& pairs, const scheduling_resource& content, const Use& use)
    -> std::expected<Placed, Failure> {
    const auto before = std::ranges::find(pairs, content.pair, &Stream::Pair::number);
    const bool held = before != pairs.end();
    const bool same = held && alike(*before, content);
    const auto keep = [&](id<MTLResource> next) {
        auto& working = streams_[operation.stream];
        std::erase_if(working, [&](const Stream::Pair& pair) { return pair.number == content.pair; });
        const bool reusable = same && !operation.allocate && content.region_count == 0U && Mapping::pages_of(before->held) == nil;
        working.push_back({.held = next, .bytes = content.bytes, .identity = content.identity, .number = content.pair, .role = content.role, .spare = reusable ? before->held : nil});
        return Placed{.resource = next};
    };
    const auto write = [&] {
        return (content.region_count != 0U     ? sparse(content, use.usage)
                : same && before->spare != nil ? std::expected<id<MTLResource>, Failure>{before->spare}
                                               : lasting(operation, content, every_usage))
            .transform(keep);
    };
    const auto alone = [&] -> std::expected<Placed, Failure> { return served(operation, plan, content) ? supplied(operation, content, use) : Placed{}; };
    return operation.stream == nullptr ? alone() : use.written ? write() : Placed{.resource = held ? before->held : nil};
}

auto Queue::Lowering::serve(Section& section) -> std::expected<void, Failure> {
    const Operation& operation = section.operation;
    return each(std::views::zip(resources_of(section.plan), section.placed), [&](const auto& row) {
        const auto& [content, place] = row;
        return each(filled(place.resource), [&](id<MTLResource> resource) {
            return each(served(operation, section.plan, content), [&](Bound& into) {
                const auto give = [&] -> std::expected<void, Failure> {
                    publish(into, resource);
                    return {};
                };
                const auto copy = [&] {
                    const auto from = static_cast<id<MTLTexture>>(resource);
                    const auto target = static_cast<id<MTLTexture>>(into.resource);
                    const bool same = !is_buffer(content) && fits(target, into.offset, content, true) && target.pixelFormat == from.pixelFormat;
                    return valid({{.holds = same, .reason = "a kept picture can be copied into a texture of its own size and format alone"}})
                        .transform([&] { section.after.emplace_back(Copy{.from = from, .into = target}); })
                        .transform_error([&](Failure refusal) { return detailed(std::move(refusal), SCHEDULING_ERROR_ROLE_KEY, content.role); });
                };
                return into.passed != 0U || into.resource == nil ? give() : copy();
            });
        });
    });
}

auto Queue::Lowering::format_of(const Operation& operation, const scheduling_resource& content) -> scheduling_format {
    const auto supplied = [&](const Bound& given) {
        const auto texture = content.source == scheduling_source_scratch ? texture_of(given.resource) : nil;
        return texture != nil ? selected_format(content.format, texture.pixelFormat, scheduling_format_any) : given.format;
    };
    return content.format == scheduling_format_any && !is_buffer(content) ? bound(operation, content.role).transform(supplied).value_or(scheduling_format_any) : content.format;
}

auto Queue::Lowering::share() -> std::expected<void, Failure> {
    std::vector<Need> needs{};
    std::map<std::uint32_t, std::size_t> numbers{};
    const auto demand = [&](Section& section, const scheduling_resource& content, const Use& use, Placed& place, std::uint32_t number) {
        const auto format = format_of(section.operation, content);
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
            std::ranges::for_each(number, [&](std::uint32_t index) {
                const auto known = kept_.find(index);
                const auto reuse = [&] { place.resource = known->second; };
                known != kept_.end() ? reuse() : demand(section, content, use, place, index);
            });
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
        const auto key = std::ranges::fold_left(needs, Digest{}, [](Digest held, const Need& need) static {
            return described(held, need.content).add(need.usage).add(need.alive.first).add(need.alive.last);
        }).value();
        const auto place = [&](const Transients& made) {
            std::ranges::for_each(std::views::zip(needs, made.resources), [](const auto& row) static {
                const auto& [need, resource] = row;
                std::ranges::for_each(need.places, [&](Placed& into) { into.resource = resource; });
            });
        };
        const auto open = [&] {
            return Transients::open(memory_, requests).transform([&](Transients made) {
                const auto bytes = made.bytes;
                auto& entry = lease_->entries.emplace_back(key, bytes, std::move(made));
                return std::ref(*data::outcomes::alternative<Transients>(entry.value));
            });
        };
        return requests.empty() ? std::expected<void, Failure>{} : data::outcomes::present(lease_->cache->take(key, lease_->entries), open).transform(place);
    });
}

// --- [PASSES]

auto Queue::Lowering::entered(const Section& section, std::vector<Step>& steps, Pass_targets& open) const -> std::expected<void, Failure> {
    constexpr auto same = [](const Target& held, const Target& next) static { return held.texture == next.texture && held.level == next.level && held.plane == next.plane && !next.cleared; };
    const auto clear = [](const auto& row) static {
        const auto& [content, use, place] = row;
        return content.source != scheduling_source_prepared && content.zeroed != 0U && use.first && place.resource != nil;
    };
    std::multimap<std::size_t, Fill> clears{};
    std::ranges::for_each(std::views::zip(resources_of(section.plan), section.uses, section.placed) | std::views::filter(clear), [&](const auto& row) {
        const auto& [content, use, place] = row;
        clears.emplace(*use.first, Fill{.range = {.buffer = static_cast<id<MTLBuffer>>(place.resource), .offset = place.offset, .length = content.bytes}});
    });
    const auto accesses = [&](const scheduling_pass& pass, bool drawn) {
        std::vector<Access> found{};
        std::ranges::for_each(references_of(pass), [&](const Reference& item) {
            const auto held = (item.kind == Reference::Kind::target) == drawn ? filled(place_of(section, item.resource).resource) : std::nullopt;
            found.append_range(held | std::views::transform([&](id<MTLResource> resource) { return Access{.resource = resource, .written = drawn || item.writes()}; }));
        });
        const auto& reached = section.operation.get().reached;
        found.append_range(reached | std::views::take(drawn ? 0UZ : reached.size()) | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource}; }));
        return found;
    };
    return each(std::views::enumerate(passes_of(section.plan)), [&](const auto& row) {
        const auto& [index, pass] = row;
        const auto [first, end] = clears.equal_range(static_cast<std::size_t>(index));
        steps.append_range(std::ranges::subrange{first, end} | std::views::values);
        return step_of(section, pass).transform([&](Step step) {
            const auto drawn = data::outcomes::alternative<Drawing>(step);
            const auto last = steps.empty() ? std::nullopt : data::outcomes::alternative<Drawing>(steps.back());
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
    Pass pass{.kernel = {}};
    return bound_at(section, stated, scheduling_stage_main, pass, pass).and_then([&] {
        const auto& [across, down, deep] = stated.group;
        const auto [resource, offset] = place_of(section, stated.counted);
        pass.kernel = kernel_of(section, stated);
        pass.grid = size_of(stated.grid);
        pass.origin = size_of(stated.origin);
        pass.unit = stated.unit;
        pass.reached.append_range(section.operation.get().reached);
        pass.group = across != 0U ? std::optional{MTLSize{.width = across, .height = std::max(down, 1U), .depth = std::max(deep, 1U)}} : std::nullopt;
        pass.weight = stated.weight > 0.0F ? static_cast<double>(stated.weight) : 1.0;
        pass.cut = stated.cut;
        pass.counted = filled(static_cast<id<MTLBuffer>>(resource)).transform([&](id<MTLBuffer> buffer) {
            const auto bytes = resources_of(section.plan)[stated.counted - 1U].bytes;
            return Range{.buffer = buffer, .offset = offset + stated.counted_offset, .length = bytes - stated.counted_offset};
        });
        return stated.draw != nullptr ? drawing_of(section, stated, *stated.draw, std::move(pass)) : std::expected<Step, Failure>{std::move(pass)};
    });
}

auto Queue::Lowering::drawing_of(const Section& section, const scheduling_pass& stated, const scheduling_draw& drawn, Pass&& pass) const -> std::expected<Step, Failure> {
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
        return MTLSize{.width = extent[0], .height = extent[1], .depth = 1U};
    };
    const auto last = drawn.primitive == scheduling_primitive_mesh && drawn.object != nullptr && *drawn.object != '\0' ? scheduling_stage_object : scheduling_stage_vertex;
    const auto writes = [&](const scheduling_argument& argument) {
        const bool changes =
            argument.stage <= last && argument.access != scheduling_access_read && (argument.kind == scheduling_argument_kind_texture || argument.kind == scheduling_argument_kind_buffer);
        return changes ? filled(place_of(section, argument.resource).resource) : std::nullopt;
    };
    constexpr auto formed = [](const scheduling_target& into, const Target& color) static {
        return Color_target{.format = color.texture.pixelFormat, .blend = into.blend, .written = into.access != scheduling_access_read};
    };
    const auto first = targets.empty() ? depth : borrowed(targets.data());
    pass.written.append_range(borrowed(stated.arguments, stated.argument_count) | std::views::transform(writes) | std::views::join);
    Drawing drawing{.size = first.transform(size).value_or(MTLSize{})};
    auto& draw = drawing.draws.emplace_back(std::move(pass));
    const auto bound = [&](std::uint32_t stage) { return bound_at(section, stated, static_cast<scheduling_stage>(stage + 1U), draw.pass, draw.stages[stage]); };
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
        .and_then([&] { return each(std::views::indices(std::to_underlying(last)), bound); })
        .transform([&] -> Step { return std::move(drawing); });
}

// --- [MEASURING]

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
        const auto measured_pass = [&](std::size_t index) { return ahead_ || passes[index].draw == nullptr; };
        return fold(std::views::indices(passes.size()) | std::views::filter(measured_pass),
            0.0,
            [&](double held, std::size_t index) { return timed(queue, trial, section, index).transform([held](double seconds) { return held + seconds; }); })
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

auto Queue::Lowering::timed(const Queue& queue, const Submission& trial, const Section& section, std::size_t index) const -> std::expected<double, Failure> {
    const auto& stated = passes_of(section.plan)[index];
    auto direct = stated;
    std::ranges::for_each(direct.grid, [counted = stated.counted != 0U](std::uint32_t& side) { side = counted ? std::max(side, 1U) : side; });
    direct.counted = 0U;
    direct.cut = stated.counted != 0U ? scheduling_axis_flags_none : stated.cut;
    const auto blank = [&] {
        Section spared{.operation = section.operation, .index = section.index, .plan = section.plan, .uses = {}, .placed = std::vector<Placed>(section.placed.size())};
        std::map<std::uint32_t, MTLTextureUsage> touched{};
        std::ranges::for_each(references_of(direct), [&](const Reference& item) { touched[item.resource] |= usage_of(item); });
        return each(touched, [&](const auto& row) {
            const auto& [place, usage] = row;
            const auto& content = resources_of(section.plan)[place - 1U];
            const auto given = [&] -> Bound {
                switch (content.source) {
                case scheduling_source_caller:
                    return bound(section.operation, content.role).value_or(Bound{});
                case scheduling_source_scratch:
                    return {.format = format_of(section.operation, content)};
                case scheduling_source_prepared:
                case scheduling_source_previous:
                case scheduling_source_next:
                    return {};
                }
            };
            return allocated(memory_, concrete(content, given(), section.operation.get().request), usage).transform([&](id<MTLResource> made) { spared.placed[place - 1U].resource = made; });
        }).and_then([&] {
              return step_of(spared, direct);
          }).and_then([&](const Step& step) { return queue.prepare(std::span{&step, 1UZ}, trial); });
    };
    const auto smaller = [&] -> std::expected<void, Failure> {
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
            const bool expensive = demand.indivisible > double{scheduling_pace_resolve(trial.pace).timeout};
            return demand.unmeasured != 0U ? grow()
                   : expensive             ? failure(Cause::unsupported, std::format("'{}' cannot be divided to finish before the timeout", stated.function))
                                           : std::expected<Demand, Failure>{demand};
        };
        return queue.demand(std::span{&step, 1UZ}).and_then(measured);
    };
    return (stated.draw != nullptr ? blank() : step_of(section, direct).and_then(measure)).transform([](const Demand& demand) static { return demand.seconds; });
}

// --- [EXECUTION]

Queue::Queue(std::shared_ptr<State> state, std::uint64_t kept)
    : state_{std::move(state)}, cache_{std::make_shared<Cache>(memory(), kept)} {}

auto Demand::fits(scheduling_pace pace) const -> bool {
    const auto resolved = scheduling_pace_resolve(pace);
    return unmeasured == 0U && seconds <= std::min(double{resolved.timeout}, std::fmax(double{resolved.command}, indivisible));
}

Schedule::~Schedule() = default;

auto Queue::recorded(std::span<const Operation> operations, bool marked, bool lent) const -> std::expected<std::vector<Step>, Failure> {
    Lowering lowering{*this, false, lent};
    return lowering.lower(operations).and_then([&] { return lowering.record(marked); });
}

auto Queue::steps(std::span<const Operation> operations) const -> std::expected<std::vector<Step>, Failure> { return recorded(operations, true); }

auto Queue::prepare(std::span<const Operation> operations) const -> std::expected<double, Failure> {
    Lowering lowering{*this, true, false};
    return lowering.lower(operations).and_then([&] { return lowering.prepare(*this); });
}

auto Queue::run(std::span<const Operation> operations, const Submission& submission) const -> std::expected<void, Failure> {
    Lowering lowering{*this, false, false};
    return followed(operations, lowering.lower(operations).and_then([&] { return lowering.run(*this, submission); }));
}

auto Queue::followed(std::span<const Operation> operations, std::expected<void, Failure> outcome) -> std::expected<void, Failure> {
    auto streams = operations | std::views::filter([&](const Operation& operation) { return !outcome && operation.stream != nullptr; }) | std::views::transform(&Operation::stream);
    std::ranges::for_each(streams, [](Stream* stream) static { stream->clear(); });
    return outcome;
}

}

#pragma clang assume_nonnull end
