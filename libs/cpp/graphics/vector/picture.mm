#include "picture.h"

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
#include <tuple>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/parameter.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/pixel_format.h"

#include "drawings.h"
#include "drawings.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using graphics::scheduling::Bound;
using graphics::scheduling::Cause;
using graphics::scheduling::Extent;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Lent;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;
using graphics::scheduling::refused;
using graphics::scheduling::reported;
using graphics::scheduling::role_mask;
using graphics::scheduling::Storing;
using graphics::scheduling::valid;
using graphics::vector::Block;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto role_count = std::size_t{vector_picture_role_ramps} + 1UZ;
constexpr auto usual_plan_bytes = 64UZ << 10U;

// --- [TYPES] ---------------------------------------------------------------------------

struct Stated_plan {
    scheduling_request request;
    bool blended;
    std::vector<std::byte> bytes;
};

struct Prepared_views {
    std::vector<vector_view> views;
    std::uint64_t scratch{};
    std::vector<std::byte> counts{};
    std::vector<Bound> resources{};
    std::vector<Stated_plan> plans{};

    auto page() const -> std::array<std::uint32_t, 2> {
        const auto farthest = [this](std::size_t axis) {
            const auto end = [axis](const vector_view& view) { return std::uint64_t{std::span{view.place}[axis]} + std::span{view.extent}[axis]; };
            return static_cast<std::uint32_t>(std::ranges::max(views | std::views::transform(end)));
        };
        return {farthest(0U), farthest(1U)};
    }
};

}

struct vector_picture {
    std::shared_ptr<Queue> queue;
    id<MTLBuffer> drawing;
    std::vector<id<MTLTexture>> images;
    std::vector<std::shared_ptr<Prepared_views>> prepared{};
    std::vector<std::byte> counts{};
};

namespace {

struct Preparing {
    std::reference_wrapper<const vector_preparation> stated;
    std::shared_ptr<Prepared_views> views;
    std::vector<std::byte> plan{};
    bool finished{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [DRAWING]

auto block_of(id<MTLBuffer> held) -> Block { return Block{*static_cast<const vector_block*>(held.contents)}; }

auto copied(const Queue& queue, const vector_drawing& stated, id<MTLBuffer> _Nullable before, std::optional<vector_change&> changed) -> std::expected<id<MTLBuffer>, Failure> {
    scheduling_refusal refusal{};
    const auto written = [&](id<MTLBuffer> _Nullable room) { return vector_drawing_write(&stated, before.contents, changed ? &*changed : nullptr, room.contents, room.length, &refusal); };
    const auto fill = [&](id<MTLBuffer> _Nullable room) -> std::expected<id<MTLBuffer>, Failure> {
        const auto size = written(room);
        const auto resized = [&] {
            return graphics::scheduling::buffer(queue.memory(), size, MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> made) {
                return written(made) == size ? std::expected<id<MTLBuffer>, Failure>{made} : refused(refusal);
            });
        };
        return size == 0UZ ? refused(refusal) : size <= room.length ? std::expected<id<MTLBuffer>, Failure>{room} : resized();
    };
    return before != nil ? graphics::scheduling::buffer(queue.memory(), before.length, MTLResourceStorageModeShared).and_then(fill) : fill(nil);
}

auto stored(const std::shared_ptr<Queue>& queue, const vector_drawing& drawing, id<MTLBuffer> _Nullable before = nil, std::optional<vector_change&> changed = {})
    -> std::expected<vector_picture, Failure> {
    auto images = borrowed(drawing.images, drawing.image_count) | std::ranges::to<std::vector<id<MTLTexture>>>();
    const auto readable = [&](id<MTLTexture> image) {
        return Extent::of(image).accepts(image, queue->device(), "images") && graphics::scheduling::grants(image, MTLTextureUsageShaderRead)
               && imaging_pixel_format_layout(image.pixelFormat, MTLBlitOptionNone).sampled == MTLDataTypeFloat;
    };
    const bool given = std::ranges::all_of(borrowed(drawing.paints, drawing.paint_count), [&](const vector_paint& paint) {
        return paint.kind != vector_paint_kind_image || std::ranges::contains(images, paint.image.handle, [](id<MTLTexture> image) static { return image.gpuResourceID._impl; });
    });
    return valid({{.holds = std::ranges::all_of(images, readable), .reason = "a paint needs a flat texture that shaders on the session device can sample as floats"},
                     {.holds = given, .reason = "a paint names a texture missing from the images of the drawing"}})
        .and_then([&] { return copied(*queue, drawing, before, changed); })
        .transform([&](id<MTLBuffer> block) { return vector_picture{.queue = queue, .drawing = block, .images = std::move(images)}; });
}

// --- [PLANS]

auto roles(std::span<const Bound> resources) -> std::uint64_t {
    return std::ranges::fold_left(
        std::views::indices(resources.size()), std::uint64_t{}, [&](std::uint64_t bits, std::size_t role) { return resources[role].resource != nil ? bits | role_mask(role) : bits; });
}

auto planned(const vector_picture& picture, const Prepared_views& views, scheduling_request request, bool blended = false, const vector_query& query = {})
    -> std::expected<std::vector<std::byte>, Failure> {
    request.held |= roles(views.resources);
    const auto& counts = views.counts.empty() ? picture.counts : views.counts;
    const vector_viewing viewing{
        .drawing = picture.drawing.contents,
        .views = views.views.data(),
        .view_count = views.views.size(),
        .counts = counts.empty() ? nullptr : counts.data(),
        .counts_size = counts.size(),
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
    return size != 0UZ && (whole || written() == size) ? std::expected<std::vector<std::byte>, Failure>{std::move(storage)} : refused(refusal);
}

auto with_plan(const vector_picture& picture, Prepared_views& views, const scheduling_request& request, bool blended, auto perform) -> std::expected<void, Failure> {
    auto& plans = views.plans;
    const auto alike = [&](const Stated_plan& held) { return held.blended == blended && held.request.wanted == request.wanted; };
    const auto found = data::outcomes::find(plans, [&](const Stated_plan& held) { return alike(held) && held.request.width == request.width && held.request.height == request.height; });
    const auto stated = [&] {
        return planned(picture, views, request, blended).and_then([&](std::vector<std::byte> bytes) {
            return perform(bytes, false).transform([&] {
                std::erase_if(plans, alike);
                plans.emplace_back(request, blended, std::move(bytes));
            });
        });
    };
    return found ? perform(found->bytes, true) : stated();
}

auto operation_of(const vector_picture& picture, std::span<const std::byte> plan, std::span<Bound> resources) -> Operation {
    return {.record = plan.data(), .resources = resources, .reached = picture.images | std::ranges::to<std::vector<id<MTLAllocation>>>()};
}

// --- [PREPARATION]

auto opened(Preparing& preparing) -> std::expected<Operation, Failure> {
    auto& [given, held, plan, finished] = preparing;
    const auto& picture = *given.get().picture;
    auto& views = *held;
    return planned(picture, views, {}).and_then([&](std::vector<std::byte> stated) {
        plan = std::move(stated);
        const auto& header = *static_cast<const scheduling_plan*>(__builtin_assume_aligned(plan.data(), alignof(scheduling_plan)));
        const auto counts = data::outcomes::find(borrowed(header.resources, header.resource_count),
            [](const scheduling_resource& content) static { return content.source == scheduling_source_caller && content.role == vector_picture_role_counts; });
        finished = !counts;
        Storing storing{.memory = picture.queue->memory()};
        std::ranges::for_each(counts, [&](const scheduling_resource& content) {
            std::ranges::fill(std::span{views.resources}.subspan(vector_picture_role_counts), Bound{});
            views.resources[content.role].resource = storing.room<std::byte>(content.bytes, MTLResourceStorageModeShared);
        });
        return storing.outcome.transform([&] { return operation_of(picture, plan, views.resources); });
    });
}

auto advanced(const Queue& queue, std::span<Preparing> preparing) -> std::expected<std::optional<std::span<Preparing>>, Failure> {
    const auto run = [&](const std::vector<Operation>& operations) { return queue.run(operations); };
    const auto read = [&] -> std::optional<std::span<Preparing>> {
        const std::span pending{std::ranges::partition(preparing, &Preparing::finished)};
        std::ranges::for_each(pending, [](Preparing& held) static {
            auto& resource = held.views->resources[vector_picture_role_counts].resource;
            const auto counts = static_cast<id<MTLBuffer>>(resource);
            held.views->counts.assign_range(borrowed(static_cast<const std::byte*>(counts.contents), counts.length));
            resource = nil;
        });
        return pending.empty() ? std::nullopt : std::optional{pending};
    };
    return preparing.empty() ? std::expected<std::optional<std::span<Preparing>>, Failure>{std::nullopt} : data::outcomes::traverse(preparing, opened).and_then(run).transform(read);
}

auto compiled(const Queue& queue, std::span<const Preparing> preparing) -> std::expected<void, Failure> {
    return each(preparing, [&](const Preparing& held) {
        const auto& given = held.stated.get();
        const auto& picture = *given.picture;
        const auto wanted = given.wanted != 0U ? std::uint64_t{given.wanted} : role_mask(block_of(picture.drawing).header().inks == 0U ? vector_picture_role_color : vector_picture_role_inks);
        const auto [width, height] = held.views->page();
        return with_plan(picture, *held.views, {.width = width, .height = height, .wanted = wanted}, false, [&](const std::vector<std::byte>& plan, bool ready) {
            const auto lower = [&] {
                auto resources = held.views->resources;
                const auto operation = operation_of(picture, plan, resources);
                return queue.prepare(std::span{&operation, 1UZ}).transform([](double) static {});
            };
            return ready ? std::expected<void, Failure>{} : lower();
        });
    });
}

auto prepared(std::span<const vector_preparation> stated) -> std::expected<void, Failure> {
    const auto pictures = stated | std::views::transform(&vector_preparation::picture);
    const auto queue = pictures.front()->queue;
    const bool together = std::ranges::all_of(pictures, [&](const vector_picture* picture) { return picture->queue == queue; });
    const auto preparing = [](const vector_preparation& given) static {
        const auto views = borrowed(given.views, given.view_count);
        const auto found = data::outcomes::find(given.picture->prepared,
            [&](const std::shared_ptr<Prepared_views>& held) { return held->scratch == given.scratch && std::ranges::equal(std::as_bytes(std::span{held->views}), std::as_bytes(views)); });
        const auto start = [&] {
            auto made = std::make_shared<Prepared_views>(views | std::ranges::to<std::vector>(), given.scratch);
            made->resources.resize(role_count);
            made->resources[vector_picture_role_drawing].resource = given.picture->drawing;
            return made;
        };
        return Preparing{.stated = given, .views = found ? *found : start(), .finished = found.has_value()};
    };
    const auto publish = [](const Preparing& held) static {
        const auto& given = held.stated.get();
        auto& kept = given.picture->prepared;
        given.picture->counts = held.views->counts;
        std::erase(kept, held.views);
        kept.insert(kept.begin(), held.views);
        kept.resize(std::min<std::size_t>(kept.size(), given.capacity > 0U ? given.capacity : 2U));
    };
    const auto traced = [&] {
        auto sets = stated | std::views::transform(preparing) | std::ranges::to<std::vector>();
        return iterate(std::span{std::ranges::partition(sets, &Preparing::finished)}, [&](std::span<Preparing> pending) {
            return advanced(*queue, pending);
        }).and_then([&](std::span<Preparing>) {
              return compiled(*queue, sets);
          }).transform([&] { std::ranges::for_each(sets, publish); });
    };
    return valid({{.holds = std::set<const vector_picture*>{std::from_range, pictures}.size() == stated.size(), .reason = "a picture is named once, with all its views"},
                     {.holds = together, .reason = "pictures prepared together belong to one session"}})
        .and_then(traced);
}

auto views_of(vector_picture& picture [[clang::lifetimebound]]) -> std::expected<std::reference_wrapper<Prepared_views>, Failure> {
    return !picture.prepared.empty() ? std::expected<std::reference_wrapper<Prepared_views>, Failure>{std::ref(*picture.prepared.front())}
                                     : failure(Cause::invalid, "the picture was not prepared since it was made or changed");
}

// --- [RESULTS]

auto draw(vector_picture& picture, std::optional<const vector_results&> results, std::invocable<const Operation&> auto perform) -> std::expected<void, Failure> {
    const auto& [... held] = results.value_or(vector_results{});
    const std::array<id<MTLTexture>, sizeof...(held)> targets{held...};
    auto given = std::views::enumerate(targets) | std::views::filter([](const auto& row) static { return std::get<1>(row) != nil; });
    const auto extent = given.empty() ? Extent{} : Extent::of(std::get<1>(given.front()));
    const auto written = [&](const auto& row) {
        const auto& [index, target] = row;
        const auto role = static_cast<std::size_t>(index);
        const auto layout = imaging_pixel_format_layout(target.pixelFormat, MTLBlitOptionNone);
        const bool numbers = role == vector_picture_role_identity ? layout.component == MTLDataTypeUInt && layout.sampled == MTLDataTypeUInt : layout.sampled == MTLDataTypeFloat && !layout.has_depth;
        const auto others = std::views::concat(picture.images, std::span{targets}.subspan(role + 1UZ));
        const auto overlaps = [&](id<MTLTexture> other) { return graphics::scheduling::aliases(target, other); };
        return extent.accepts(target, picture.queue->device(), "results").and_then([&] {
            return valid(
                {{.holds = numbers && layout.block.width == 1UZ && layout.block.height == 1UZ && graphics::scheduling::grants(target, MTLTextureUsageShaderWrite),
                     .reason = "shaders must be able to write identity as 32-bit unsigned integers and other results as floats"},
                    {.holds = std::ranges::none_of(others, overlaps), .reason = "a result overlaps an image of a paint or another result"}});
        });
    };
    const bool blended = !results;
    return valid({{.holds = blended || extent.width > 0U, .reason = "a picture is drawn into at least one texture"}})
        .and_then([&] { return each(given, written); })
        .and_then([&] { return views_of(picture); })
        .and_then([&](Prepared_views& views) {
            auto resources = views.resources;
            std::ranges::transform(targets, resources.begin(), [](id<MTLTexture> target) static { return Bound{.resource = target}; });
            const auto [width, height] = blended ? views.page() : std::array{static_cast<std::uint32_t>(extent.width), static_cast<std::uint32_t>(extent.height)};
            const auto wanted = blended ? role_mask(vector_picture_role_color) : roles(std::span{resources}.first(targets.size()));
            return with_plan(picture, views, {.width = width, .height = height, .wanted = wanted}, blended, [&](const std::vector<std::byte>& plan, bool) {
                return std::invoke(perform, operation_of(picture, plan, resources));
            });
        });
}

auto answer(vector_picture& picture, const vector_query& query, id<MTLBuffer> points, id<MTLBuffer> hits, std::invocable<const Operation&> auto perform) -> std::expected<void, Failure> {
    return valid({{.holds = points.device == picture.queue->device() && hits.device == picture.queue->device(), .reason = "query buffers must belong to the session device"},
                     {.holds = !graphics::scheduling::aliases(points, hits), .reason = "the query points overlap the hits"}})
        .and_then([&] { return views_of(picture); })
        .and_then([&](const Prepared_views& views) {
            auto resources = views.resources;
            resources[vector_picture_role_points].resource = points;
            resources[vector_picture_role_hits].resource = hits;
            const scheduling_request request{.held = role_mask(vector_picture_role_points), .wanted = role_mask(vector_picture_role_hits)};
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
    return reported(error, [&] { return stored(session->queue, *drawing).transform([&](vector_picture made) { *picture = std::make_unique<vector_picture>(std::move(made)).release(); }); });
}

auto vector_picture_update(vector_picture* picture, const vector_drawing* drawing, vector_change* _Nullable changed, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return stored(picture->queue, *drawing, picture->drawing, borrowed(changed)).transform([&](vector_picture made) {
            const bool same = std::ranges::equal(block_of(picture->drawing).bytes, block_of(made.drawing).bytes);
            picture->prepared.resize(same ? picture->prepared.size() : 0UZ);
            picture->drawing = same ? picture->drawing : made.drawing;
            picture->images = std::move(made.images);
        });
    });
}

auto vector_picture_prepare(const vector_preparation* _Nullable pictures [[clang::noescape]], size_t count, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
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
