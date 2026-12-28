#include "picture.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "drawings.h"
#include "drawings.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using graphics::scheduling::Bound;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Lent;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;
using graphics::scheduling::refused;
using graphics::scheduling::reported;
using graphics::scheduling::Storing;
using graphics::scheduling::valid;
using graphics::vector::Block;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto role_count = std::size_t{vector_picture_role_ramps} + 1UZ;
constexpr auto result_count = sizeof(vector_results) / sizeof(void*);
constexpr auto usual_plan_bytes = 64UZ << 10U;
constexpr auto role_bit = [](std::size_t role) static { return std::uint64_t{1} << role; };

// --- [TYPES] ---------------------------------------------------------------------------

struct Stated_plan {
    scheduling_request request;
    bool blended;
    std::vector<std::byte> bytes;
};

struct Prepared_views {
    std::vector<vector_view> views;
    std::uint64_t scratch;
    std::vector<std::byte> counts{};
    std::vector<Bound> resources{};
    std::vector<Stated_plan> plans{};

    auto held() const -> std::uint64_t {
        return std::ranges::fold_left(std::views::enumerate(resources), std::uint64_t{}, [](std::uint64_t bits, const auto& row) static {
            const auto& [role, bound] = row;
            return bound.resource != nil ? bits | role_bit(static_cast<std::size_t>(role)) : bits;
        });
    }

    auto page() const -> std::array<std::uint32_t, 2> {
        const auto farthest = [this](std::size_t axis) {
            return std::ranges::max(views | std::views::transform([axis](const vector_view& view) { return std::span{view.place}[axis] + std::span{view.extent}[axis]; }));
        };
        return {farthest(0U), farthest(1U)};
    }
};

}

struct vector_picture {
    std::shared_ptr<Queue> queue;
    id<MTLBuffer> drawing;
    std::vector<id<MTLTexture>> images;
    std::vector<Prepared_views> prepared{};
    std::vector<std::byte> counts{};
};

namespace {

struct Preparing {
    std::reference_wrapper<vector_picture> picture;
    Prepared_views views;
    std::vector<std::byte> plan{};
    bool finished{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWING]

auto block_of(id<MTLBuffer> held) -> Block { return Block{*static_cast<const vector_block*>(held.contents)}; }

auto copied(const Queue& queue, const vector_drawing& stated, id<MTLBuffer> _Nullable before, std::optional<vector_change&> changed) -> std::expected<id<MTLBuffer>, Failure> {
    constexpr auto spare = 8UZ;
    scheduling_refusal refusal{};
    const auto written = [&](id<MTLBuffer> _Nullable room) { return vector_drawing_write(&stated, before.contents, changed ? &*changed : nullptr, room.contents, room.length, &refusal); };
    const auto fill = [&](id<MTLBuffer> _Nullable room) -> std::expected<id<MTLBuffer>, Failure> {
        const auto size = written(room);
        const auto resized = [&] {
            return graphics::scheduling::buffer(queue.memory(), size + size / spare, MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> made) {
                return written(made) != 0UZ ? std::expected<id<MTLBuffer>, Failure>{made} : refused(refusal);
            });
        };
        return size == 0UZ ? refused(refusal) : size <= room.length ? std::expected<id<MTLBuffer>, Failure>{room} : resized();
    };
    return before != nil ? graphics::scheduling::buffer(queue.memory(), before.length, MTLResourceStorageModeShared).and_then(fill) : fill(nil);
}

auto images_of(const Queue& queue, const vector_drawing& drawing) -> std::expected<std::vector<id<MTLTexture>>, Failure> {
    auto images = borrowed(drawing.images, drawing.image_count) | std::ranges::to<std::vector<id<MTLTexture>>>();
    const bool readable = std::ranges::all_of(images, [&](id<MTLTexture> image) { return image.device == queue.device() && graphics::scheduling::grants(image, MTLTextureUsageShaderRead); });
    return valid({{.holds = readable, .reason = "an image of a paint needs a texture on the device of the session that shaders can read"}}).transform([&] { return std::move(images); });
}

// --- [PLANS]

auto plan_of(std::span<const std::byte> storage [[clang::lifetimebound]]) -> const scheduling_plan& {
    return *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
}

auto resources_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_resource> { return borrowed(plan.resources, plan.resource_count); }

auto names(const scheduling_plan& plan, std::size_t role) -> bool {
    return std::ranges::any_of(resources_of(plan), [role](const scheduling_resource& content) { return content.source == scheduling_source_caller && content.role == role; });
}

auto planned(const vector_picture& picture, const Prepared_views& views, scheduling_request request, bool blended = false, const vector_query& query = {})
    -> std::expected<std::vector<std::byte>, Failure> {
    request.held |= views.held();
    const vector_viewing viewing{
        .drawing = picture.drawing.contents,
        .views = views.views.data(),
        .view_count = views.views.size(),
        .counts = views.counts.empty() ? nullptr : views.counts.data(),
        .counts_size = views.counts.size(),
        .scratch = views.scratch,
        .blended = blended ? 1U : 0U,
        .query = query
    };
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(usual_plan_bytes);
    const auto written = [&] { return vector_picture_plan(&viewing, &request, storage.data(), storage.size(), &refusal); };
    const auto size = written();
    const bool whole = size <= storage.size();
    storage.resize(size);
    return size != 0UZ && (whole || written() != 0UZ) ? std::expected<std::vector<std::byte>, Failure>{std::move(storage)} : refused(refusal);
}

MEANING("Plan of a picture into results of one size, stated once for the views prepared last") auto kept_plan(
    vector_picture& picture [[clang::lifetimebound]], const scheduling_request& request, bool blended = false) -> std::expected<std::reference_wrapper<const std::vector<std::byte>>, Failure> {
    auto& views = picture.prepared.front();
    const auto alike = [&](const Stated_plan& held) { return held.blended == blended && held.request.wanted == request.wanted; };
    const auto found = std::ranges::find_if(views.plans, alike);
    const auto stated = [&] {
        return planned(picture, views, request, blended).transform([&](std::vector<std::byte> bytes) {
            std::erase_if(views.plans, alike);
            return std::cref(views.plans.emplace_back(request, blended, std::move(bytes)).bytes);
        });
    };
    const bool current = found != views.plans.end() && found->request.width == request.width && found->request.height == request.height;
    return current ? std::expected<std::reference_wrapper<const std::vector<std::byte>>, Failure>{std::cref(found->bytes)} : stated();
}

auto operation_of(const vector_picture& picture, std::span<const std::byte> plan, std::span<Bound> resources) -> Operation {
    return {.record = plan.data(), .resources = resources, .reached = picture.images | std::ranges::to<std::vector<id<MTLAllocation>>>()};
}

// --- [PREPARATION]

auto started(vector_picture& picture, const vector_preparation& stated) -> Preparing {
    Prepared_views views{
        .views = borrowed(stated.views, stated.view_count) | std::ranges::to<std::vector>(), .scratch = stated.scratch, .counts = picture.counts, .resources = std::vector<Bound>(role_count)
    };
    views.resources[vector_picture_role_drawing].resource = picture.drawing;
    return {.picture = picture, .views = std::move(views)};
}

auto alike(const Prepared_views& held, const vector_preparation& stated) -> bool {
    return held.scratch == stated.scratch && std::ranges::equal(std::as_bytes(std::span{held.views}), std::as_bytes(borrowed(stated.views, stated.view_count)));
}

auto opened(Preparing& preparing) -> std::expected<void, Failure> {
    auto& [prepared_for, views, plan, finished] = preparing;
    const auto& picture = prepared_for.get();
    const auto asked = [&] { return planned(picture, views, {}); };
    const auto counted_again = [&](std::vector<std::byte> stated) {
        const auto restart = [&] {
            views.resources = std::vector<Bound>(role_count);
            views.resources[vector_picture_role_drawing].resource = picture.drawing;
            return asked();
        };
        return views.resources[vector_picture_role_lists].resource != nil && names(plan_of(stated), vector_picture_role_counts) ? restart()
                                                                                                                                : std::expected<std::vector<std::byte>, Failure>{std::move(stated)};
    };
    return asked().and_then(counted_again).and_then([&](std::vector<std::byte> stated) {
        plan = std::move(stated);
        finished = !names(plan_of(plan), vector_picture_role_counts);
        Storing storing{.memory = picture.queue->memory()};
        std::ranges::for_each(resources_of(plan_of(plan)) | std::views::filter([](const scheduling_resource& content) static { return content.role == vector_picture_role_counts; }),
            [&](const scheduling_resource& content) { views.resources[content.role].resource = storing.room<std::byte>(content.bytes, MTLResourceStorageModeShared); });
        return storing.outcome;
    });
}

auto advanced(const Queue& queue, std::span<Preparing> preparing) -> std::expected<std::optional<std::size_t>, Failure> {
    auto open = preparing | std::views::filter(std::not_fn(&Preparing::finished)) | std::views::transform([](Preparing& held [[clang::lifetimebound]]) static {
        return std::ref(held);
    }) | std::ranges::to<std::vector>();
    const auto run = [&] {
        const auto operations = open | std::views::transform([](Preparing& held) static { return operation_of(held.picture, held.plan, held.views.resources); }) | std::ranges::to<std::vector>();
        return queue.run(operations);
    };
    const auto read = [&] -> std::optional<std::size_t> {
        std::ranges::for_each(open, [](Preparing& held) static {
            const auto counts = static_cast<id<MTLBuffer>>(std::exchange(held.views.resources[vector_picture_role_counts].resource, nil));
            auto found = borrowed(static_cast<const std::byte*>(counts.contents), counts.length) | std::ranges::to<std::vector>();
            held.views.counts = found.empty() ? std::exchange(held.views.counts, {}) : std::move(found);
        });
        return static_cast<std::size_t>(std::ranges::count(preparing, false, &Preparing::finished));
    };
    return open.empty() ? std::expected<std::optional<std::size_t>, Failure>{std::nullopt} : each(open, opened).and_then(run).transform(read);
}

auto compiled(const Queue& queue, std::span<const vector_preparation> stated) -> std::expected<void, Failure> {
    return each(stated, [&](const vector_preparation& given) {
        auto& picture = *given.picture;
        const auto wanted = given.wanted != 0U ? std::uint64_t{given.wanted} : role_bit(block_of(picture.drawing).header().inks == 0U ? vector_picture_role_color : vector_picture_role_inks);
        const auto lowered = [&] {
            auto resources = picture.prepared.front().resources;
            const auto [width, height] = picture.prepared.front().page();
            return kept_plan(picture, {.width = width, .height = height, .wanted = wanted}).and_then([&](const std::vector<std::byte>& plan) {
                const auto operation = operation_of(picture, plan, resources);
                return queue.prepare(std::span{&operation, 1UZ}).transform([](double) static {});
            });
        };
        const bool drawn = std::ranges::any_of(picture.prepared.front().plans, [&](const Stated_plan& held) { return !held.blended && held.request.wanted == wanted; });
        return drawn ? std::expected<void, Failure>{} : lowered();
    });
}

auto prepared(std::span<const vector_preparation> stated) -> std::expected<void, Failure> {
    const auto drawable = [](const vector_preparation& given) static {
        const auto views = borrowed(given.views, given.view_count);
        return !views.empty() && std::ranges::all_of(views, [](const vector_view& view) static { return view.extent[0] > 0U && view.extent[1] > 0U; });
    };
    const auto pictures = stated | std::views::transform(&vector_preparation::picture);
    const auto queue = pictures.front()->queue;
    const bool together = std::ranges::all_of(pictures, [&](const vector_picture* picture) { return picture->queue == queue; });
    const auto traced = [&] {
        std::vector<Preparing> preparing{};
        std::ranges::for_each(stated, [&](const vector_preparation& given) {
            auto& kept = given.picture->prepared;
            const auto found = std::ranges::find_if(kept, [&](const Prepared_views& views) { return alike(views, given); });
            const bool absent = found == kept.end();
            const auto capacity = given.capacity > 0U ? given.capacity : 2U;
            std::ranges::rotate(kept.begin(), found, absent ? found : std::next(found));
            kept.resize(std::min(kept.size(), std::size_t{capacity} - std::size_t{absent}));
            preparing.append_range(std::views::repeat(std::cref(given), absent ? 1 : 0) | std::views::transform([](const vector_preparation& entry) static { return started(*entry.picture, entry); }));
        });
        return iterate(preparing.size(), [&](std::size_t) { return advanced(*queue, preparing); }).transform([&](std::size_t) {
            std::ranges::for_each(preparing, [](Preparing& held) static {
                held.picture.get().counts = held.views.counts;
                auto& kept = held.picture.get().prepared;
                kept.insert(kept.begin(), std::move(held.views));
            });
        });
    };
    return valid({{.holds = std::ranges::all_of(stated, drawable), .reason = "a picture is prepared for at least one view, and each view has at least one pixel"},
                     {.holds = std::set<const vector_picture*>{std::from_range, pictures}.size() == stated.size(), .reason = "a picture is named once, with all its views"},
                     {.holds = together, .reason = "pictures prepared together belong to one session"}})
        .and_then(traced)
        .and_then([&] { return compiled(*queue, stated); });
}

auto views_of(vector_picture& picture [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<const Prepared_views>, Failure> {
    return !picture.prepared.empty() ? std::expected<std::reference_wrapper<const Prepared_views>, Failure>{std::cref(picture.prepared.front())}
                                     : failure(Cause::invalid, "the picture was not prepared since it was made or changed");
}

// --- [RESULTS]

auto writable(const vector_picture& picture, std::span<const id<MTLTexture>> targets) -> std::expected<void, Failure> {
    constexpr std::array identity_formats{MTLPixelFormatR32Uint, MTLPixelFormatRG32Uint, MTLPixelFormatRGBA32Uint};
    auto given = targets | std::views::filter([](id<MTLTexture> target) static { return target != nil; });
    const auto written = [&](id<MTLTexture> target) { return target.device == picture.queue->device() && (target.usage & MTLTextureUsageShaderWrite) != 0U; };
    const auto apart = [&](id<MTLTexture> target) { return std::ranges::none_of(picture.images, [&](id<MTLTexture> image) { return graphics::scheduling::aliases(target, image); }); };
    const auto typed = [&](const auto& row) {
        const auto& [role, target] = row;
        return target == nil || std::ranges::contains(identity_formats, target.pixelFormat) == (static_cast<std::size_t>(role) == vector_picture_role_identity);
    };
    return valid(
        {{.holds = !given.empty(), .reason = "a picture is drawn into at least one texture"},
            {.holds = std::ranges::all_of(given, written), .reason = "every result needs a texture on the device of the session that shaders can write"},
            {.holds = std::ranges::all_of(std::views::enumerate(targets), typed), .reason = "identity goes into 32-bit unsigned integers, and every other result into a format of numbers"},
            {.holds = std::ranges::all_of(given, apart), .reason = "a result overlaps an image of a paint"}});
}

auto draw(vector_picture& picture, std::optional<const vector_results&> results, std::invocable<const Operation&> auto perform) -> std::expected<void, Failure> {
    const bool blended = !results;
    const auto [color, inks, later_inks, coverage, distance, multichannel_distance, stroke, identity] = results.value_or(vector_results{});
    const std::array<id<MTLTexture>, result_count> targets{color, inks, later_inks, coverage, distance, multichannel_distance, stroke, identity};
    return (blended ? std::expected<void, Failure>{} : writable(picture, targets)).and_then([&] { return views_of(picture); }).and_then([&](const Prepared_views& views) {
        auto resources = views.resources;
        std::ranges::transform(targets, resources.begin(), [](id<MTLTexture> target) static { return Bound{.resource = target}; });
        const auto given = std::ranges::find_if(targets, [](id<MTLTexture> target) static { return target != nil; });
        const auto [width, height] = blended ? views.page() : std::array{static_cast<std::uint32_t>((*given).width), static_cast<std::uint32_t>((*given).height)};
        const auto filled = std::ranges::fold_left(
            std::views::indices(targets.size()) | std::views::filter([&](std::size_t role) { return targets[role] != nil; }) | std::views::transform(role_bit), std::uint64_t{}, std::bit_or{});
        const auto wanted = blended ? role_bit(vector_picture_role_color) : filled;
        return kept_plan(picture, {.width = width, .height = height, .wanted = wanted}, blended).and_then([&](const std::vector<std::byte>& plan) {
            return std::invoke(perform, operation_of(picture, plan, resources));
        });
    });
}

auto answer(vector_picture& picture, const vector_query& query, id<MTLBuffer> points, id<MTLBuffer> hits, std::invocable<const Operation&> auto perform) -> std::expected<void, Failure> {
    return views_of(picture).and_then([&](const Prepared_views& views) {
        auto resources = views.resources;
        resources[vector_picture_role_points].resource = points;
        resources[vector_picture_role_hits].resource = hits;
        const scheduling_request request{.held = role_bit(vector_picture_role_points), .wanted = role_bit(vector_picture_role_hits)};
        return planned(picture, views, request, false, query).and_then([&](const std::vector<std::byte>& plan) { return std::invoke(perform, operation_of(picture, plan, resources)); });
    });
}

// --- [COMMANDS]

auto performed(const vector_picture& picture, std::optional<scheduling_commands&> commands, std::optional<void* _Nullable&> retained, auto work) -> std::expected<void, Failure> {
    id<NSObject> held = nil;
    const auto perform = [&](const Operation& operation) {
        const std::span operations{&operation, 1UZ};
        const auto written = commands ? picture.queue->encode(operations, *commands) : Lent{.outcome = picture.queue->run(operations)};
        held = written.retained;
        return written.outcome;
    };
    const auto outcome = valid({{.holds = !commands || retained || [commands->current conformsToProtocol:@protocol(MTLCommandBuffer)],
                                   .reason = "commands other than a Metal 3 command buffer need a place for what they retain"}})
                             .and_then([&] { return std::invoke(work, perform); });
    std::ranges::for_each(retained, [&](void* _Nullable& into) { into = (__bridge_retained void*)held; });
    return outcome;
}

}

// --- [INTERFACE]

auto vector_picture_create(graphics_session* session, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& queue = session->queue;
        return images_of(*queue, *drawing).and_then([&](std::vector<id<MTLTexture>> images) {
            return copied(*queue, *drawing, nil, std::nullopt).transform([&](id<MTLBuffer> block) {
                *picture = std::make_unique<vector_picture>(vector_picture{.queue = queue, .drawing = block, .images = std::move(images)}).release();
            });
        });
    });
}

auto vector_picture_update(vector_picture* picture, const vector_drawing* drawing, vector_change* _Nullable changed, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return images_of(*picture->queue, *drawing).and_then([&](std::vector<id<MTLTexture>> images) {
            return copied(*picture->queue, *drawing, picture->drawing, borrowed(changed)).transform([&](id<MTLBuffer> block) {
                const bool same = std::ranges::equal(block_of(picture->drawing).bytes, block_of(block).bytes);
                picture->prepared.resize(same ? picture->prepared.size() : 0UZ);
                picture->drawing = same ? picture->drawing : block;
                picture->images = std::move(images);
            });
        });
    });
}

auto vector_picture_prepare(const vector_preparation* _Nullable pictures, size_t count, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto stated = borrowed(pictures, count);
        return stated.empty() ? std::expected<void, Failure>{} : prepared(stated);
    });
}

auto vector_picture_draw(
    vector_picture* picture, const vector_results* _Nullable results, scheduling_commands* _Nullable commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const bool passing = commands != nullptr && commands->attachments != nullptr;
        return performed(*picture, borrowed(commands), borrowed(retained), [&](const auto& perform) {
            return valid({{.holds = (results == nullptr) == passing, .reason = "a picture is drawn into textures, or into an open render pass and nothing else"},
                             {.holds = !passing || commands->attachments->color_formats[0] != 0U, .reason = "a picture is drawn into the first color attachment of a pass"}})
                .and_then([&] { return draw(*picture, borrowed(results), perform); });
        });
    });
}

auto vector_picture_query(vector_picture* picture,
    const vector_query* query,
    METAL_OBJECT(MTLBuffer) points,
    METAL_OBJECT(MTLBuffer) hits,
    scheduling_commands* _Nullable commands,
    void* _Nullable* _Nullable retained,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] { return performed(*picture, borrowed(commands), borrowed(retained), [&](const auto& perform) { return answer(*picture, *query, points, hits, perform); }); });
}

auto vector_picture_destroy(vector_picture* _Nullable picture) noexcept -> void { std::default_delete<vector_picture>{}(picture); }

#pragma clang assume_nonnull end
