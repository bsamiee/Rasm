#include "picture.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <tuple>
#include <utility>
#include <vector>

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pipelines.hpp"
#include "graphics/scheduling/plan.h"
#include "graphics/scheduling/schedule.hpp"
#include "graphics/scheduling/transients.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::iterate;
using data::outcomes::traverse;
using graphics::scheduling::Bound;
using graphics::scheduling::Cause;
using graphics::scheduling::Executor;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::refused;
using graphics::scheduling::reported;
using graphics::scheduling::required;
using graphics::scheduling::Storing;
using graphics::scheduling::valid;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto role_count = std::size_t{vector_picture_role_ramps} + 1UZ;
constexpr auto result_count = sizeof(vector_results) / sizeof(void*);

// --- [TYPES] ---------------------------------------------------------------------------

struct Prepared_views {
    std::vector<vector_view> views;
    std::uint64_t scratch;
    std::vector<std::byte> counts{};
    std::vector<Bound> resources{};

    auto held() const -> std::uint64_t {
        return std::ranges::fold_left(std::views::enumerate(resources), std::uint64_t{}, [](std::uint64_t bits, const auto& row) static {
            const auto& [role, bound] = row;
            return bound.resource != nil ? bits | (std::uint64_t{1} << role) : bits;
        });
    }

    auto page() const -> std::array<std::uint32_t, 2> {
        const auto farthest = [this](std::size_t axis) {
            return std::ranges::max(views | std::views::transform([axis](const vector_view& view) { return std::span{view.place}[axis] + std::span{view.extent}[axis]; }));
        };
        return {farthest(0U), farthest(1U)};
    }
};

struct Bound_slot {
    scheduling_stage stage;
    std::size_t index;
    id<MTLBuffer> _Nullable buffer;
    std::size_t offset;
};

struct Tile_draw {
    id<MTLRenderPipelineState> state;
    std::vector<Bound_slot> slots;
    NSUInteger corners;
    NSUInteger tiles;
};

}

struct vector_picture {
    Executor executor;
    id<MTLBuffer> drawing;
    std::vector<id<MTLTexture>> images;
    std::optional<Prepared_views> prepared{};
    std::map<std::tuple<std::string, bool, std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)>>, id<MTLRenderPipelineState>> pipelines{};
};

namespace {

struct Preparing {
    vector_picture& picture;
    Prepared_views views;
    std::vector<std::byte> plan{};
    bool finished{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto role_bit = [](std::size_t role) static { return std::uint64_t{1} << role; };

auto storing_of(const vector_picture& picture) -> Storing {
    const auto memory = picture.executor.queue().memory();
    return {.device = memory.device, .host = memory.host};
}

auto kept(auto objects) -> id<NSObject> {
    return static_cast<id<NSObject>>([^{
        static_cast<void>(objects);
    } copy]);
}

auto hand(void* _Nullable* _Nullable retained, id<NSObject> _Nullable held) -> void {
    std::ranges::for_each(borrowed(retained), [&](void* _Nullable& into) { into = (__bridge_retained void*)held; });
}

// --- [DRAWING]

auto copied(const Executor& executor, const vector_drawing& stated, id<MTLBuffer> _Nullable before, packed_float4& changed) -> std::expected<id<MTLBuffer>, Failure> {
    scheduling_refusal refusal{};
    const auto write = [&](void* _Nullable storage, std::size_t size) { return vector_drawing_write(&stated, before.contents, &changed, storage, size, &refusal); };
    const auto size = write(nullptr, 0UZ);
    const auto filled = [&](id<MTLBuffer> made) { return write(made.contents, size) != 0UZ ? std::expected<id<MTLBuffer>, Failure>{made} : refused(refusal); };
    return size != 0UZ ? graphics::scheduling::buffer(executor.queue().memory(), size, MTLResourceStorageModeShared).and_then(filled) : refused(refusal);
}

auto images_of(const Executor& executor, const vector_drawing& drawing) -> std::expected<std::vector<id<MTLTexture>>, Failure> {
    auto images = viewed(drawing.images, drawing.image_count) | std::ranges::to<std::vector<id<MTLTexture>>>();
    const bool readable = std::ranges::all_of(
        images, [&](id<MTLTexture> image) { return image.device == executor.queue().device() && (image.usage == MTLTextureUsageUnknown || (image.usage & MTLTextureUsageShaderRead) != 0U); });
    return valid({{.holds = readable, .reason = "an image of a paint needs a texture on the device of the session that shaders can read"}}).transform([&] { return std::move(images); });
}

// --- [PLANS]

auto plan_of(std::span<const std::byte> storage [[clang::lifetimebound]]) -> const scheduling_plan& {
    return *static_cast<const scheduling_plan*>(__builtin_assume_aligned(storage.data(), alignof(scheduling_plan)));
}

auto resources_of(const scheduling_plan& plan [[clang::lifetimebound]]) -> std::span<const scheduling_resource> { return viewed(plan.resources, plan.resource_count); }

auto names(const scheduling_plan& plan, std::size_t role) -> bool {
    return std::ranges::any_of(resources_of(plan), [role](const scheduling_resource& content) { return content.source == scheduling_source_caller && content.role == role; });
}

auto planned(const vector_picture& picture, const Prepared_views& views, scheduling_request request, bool blended = false) -> std::expected<std::vector<std::byte>, Failure> {
    request.held = views.held();
    const vector_viewing viewing{
        .drawing = picture.drawing.contents,
        .views = views.views.data(),
        .view_count = views.views.size(),
        .counts = views.counts.empty() ? nullptr : views.counts.data(),
        .scratch = views.scratch,
        .blended = blended ? 1U : 0U
    };
    scheduling_refusal refusal{};
    std::vector<std::byte> storage(vector_picture_plan(&viewing, &request, nullptr, 0U, &refusal));
    const auto written = [&] { return vector_picture_plan(&viewing, &request, storage.data(), storage.size(), &refusal) != 0U; };
    return !storage.empty() && written() ? std::expected<std::vector<std::byte>, Failure>{std::move(storage)} : refused(refusal);
}

auto operation_of(const vector_picture& picture, std::span<const std::byte> plan, std::span<Bound> resources) -> Operation {
    return {.record = plan.data(), .resources = resources, .reached = picture.images | std::ranges::to<std::vector<id<MTLAllocation>>>()};
}

auto drawn(const vector_picture& picture, const Prepared_views& views, std::array<std::uint32_t, 2> extent, std::uint64_t wanted, bool blended = false)
    -> std::expected<std::vector<std::byte>, Failure> {
    return planned(picture, views, {.width = extent[0], .height = extent[1], .wanted = wanted}, blended).and_then([&](std::vector<std::byte> plan) -> std::expected<std::vector<std::byte>, Failure> {
        const auto asked = std::views::indices(result_count) | std::views::filter([wanted](std::size_t role) { return (wanted & role_bit(role)) != 0U; });
        const bool made = std::ranges::all_of(asked, [&](std::size_t role) { return names(plan_of(plan), role); });
        return made ? std::expected<std::vector<std::byte>, Failure>{std::move(plan)} : failure(Cause::unsupported, "the passes of a picture do not make every result asked for");
    });
}

// --- [PREPARATION]

auto started(vector_picture& picture, const vector_preparation& stated) -> Preparing {
    Prepared_views views{.views = viewed(stated.views, stated.view_count) | std::ranges::to<std::vector>(), .scratch = stated.scratch, .resources = std::vector<Bound>(role_count)};
    views.resources[vector_picture_role_drawing].resource = picture.drawing;
    return {.picture = picture, .views = std::move(views)};
}

auto alike(const Prepared_views& held, const vector_preparation& stated) -> bool {
    return held.scratch == stated.scratch && std::ranges::equal(std::as_bytes(std::span{held.views}), std::as_bytes(viewed(stated.views, stated.view_count)));
}

auto opened(Preparing& preparing) -> std::expected<void, Failure> {
    auto& [picture, views, plan, finished] = preparing;
    const auto asked = [&] { return planned(picture, views, {}); };
    const auto counted_again = [&](std::vector<std::byte> stated) {
        const auto restart = [&] {
            views.resources = std::vector<Bound>(role_count);
            views.resources[vector_picture_role_drawing].resource = picture.drawing;
            return asked();
        };
        return !views.counts.empty() && names(plan_of(stated), vector_picture_role_counts) ? restart() : std::expected<std::vector<std::byte>, Failure>{std::move(stated)};
    };
    return asked().and_then(counted_again).and_then([&](std::vector<std::byte> stated) {
        plan = std::move(stated);
        finished = !names(plan_of(plan), vector_picture_role_counts);
        auto storing = storing_of(picture);
        std::ranges::for_each(resources_of(plan_of(plan)) | std::views::filter([](const scheduling_resource& content) static { return content.source == scheduling_source_caller; }),
            [&](const scheduling_resource& content) {
                auto& bound = views.resources[content.role];
                const auto options = content.role == vector_picture_role_counts ? MTLResourceStorageModeShared : MTLResourceStorageModePrivate;
                bound.resource = bound.resource != nil ? bound.resource : static_cast<id<MTLResource>>(storing.room<std::byte>(content.bytes, options));
            });
        return storing.outcome;
    });
}

auto advanced(const Executor& executor, std::span<Preparing> preparing) -> std::expected<std::optional<std::size_t>, Failure> {
    auto open = preparing | std::views::filter(std::not_fn(&Preparing::finished)) | std::views::transform([](Preparing& held) static { return std::ref(held); }) | std::ranges::to<std::vector>();
    const auto run = [&] {
        const auto operations = open | std::views::transform([](Preparing& held) static { return operation_of(held.picture, held.plan, held.views.resources); }) | std::ranges::to<std::vector>();
        return executor.run(operations);
    };
    const auto read = [&]() -> std::optional<std::size_t> {
        std::ranges::for_each(open, [](Preparing& held) static {
            const auto counts = static_cast<id<MTLBuffer>>(std::exchange(held.views.resources[vector_picture_role_counts].resource, nil));
            auto found = viewed(static_cast<const std::byte*>(counts.contents), counts.length) | std::ranges::to<std::vector>();
            held.views.counts = found.empty() ? std::exchange(held.views.counts, {}) : std::move(found);
        });
        return static_cast<std::size_t>(std::ranges::count(preparing, false, &Preparing::finished));
    };
    return open.empty() ? std::expected<std::optional<std::size_t>, Failure>{std::nullopt} : each(open, opened).and_then(run).transform(read);
}

auto compiled(const Executor& executor, std::span<const vector_preparation> stated) -> std::expected<void, Failure> {
    const auto plan = [](const vector_preparation& given) static {
        const auto& views = *given.picture->prepared;
        return drawn(*given.picture, views, views.page(), given.wanted != 0U ? given.wanted : role_bit(vector_picture_role_color));
    };
    return traverse(stated, plan).and_then([&](const std::vector<std::vector<std::byte>>& plans) {
        auto resources = stated | std::views::transform([](const vector_preparation& given) static { return given.picture->prepared->resources; }) | std::ranges::to<std::vector>();
        const auto operations =
            std::views::zip_transform(
                [](const vector_preparation& given, std::span<const std::byte> made, std::span<Bound> bound) static { return operation_of(*given.picture, made, bound); }, stated, plans, resources)
            | std::ranges::to<std::vector>();
        return executor.prepare(operations).transform([](double) static {});
    });
}

auto prepared(std::span<const vector_preparation> stated) -> std::expected<void, Failure> {
    const auto drawable = [](const vector_preparation& given) static {
        const auto views = viewed(given.views, given.view_count);
        return !views.empty() && std::ranges::all_of(views, [](const vector_view& view) static { return view.extent[0] > 0U && view.extent[1] > 0U; });
    };
    const auto pictures = stated | std::views::transform(&vector_preparation::picture);
    const auto& executor = pictures.front()->executor;
    const bool together = std::ranges::all_of(pictures, [&](const vector_picture* picture) { return &picture->executor.queue() == &executor.queue(); });
    const auto traced = [&] {
        auto preparing = stated
                         | std::views::filter([](const vector_preparation& given) static { return !given.picture->prepared || !alike(*given.picture->prepared, given); })
                         | std::views::transform([](const vector_preparation& given) static { return started(*given.picture, given); })
                         | std::ranges::to<std::vector>();
        std::ranges::for_each(preparing, [](Preparing& held) static { held.picture.prepared.reset(); });
        return iterate(preparing.size(), [&](std::size_t) { return advanced(executor, preparing); }).transform([&](std::size_t) {
            std::ranges::for_each(preparing, [](Preparing& held) static { held.picture.prepared = std::move(held.views); });
        });
    };
    return valid({{.holds = std::ranges::all_of(stated, drawable), .reason = "a picture is prepared for at least one view, and each view has at least one pixel"},
                     {.holds = std::set<const vector_picture*>{std::from_range, pictures}.size() == stated.size(), .reason = "a picture is named once, with all its views"},
                     {.holds = together, .reason = "pictures prepared together belong to one session"}})
        .and_then(traced)
        .and_then([&] { return compiled(executor, stated); });
}

auto views_of(vector_picture& picture) -> std::expected<std::reference_wrapper<const Prepared_views>, Failure> {
    return picture.prepared ? std::expected<std::reference_wrapper<const Prepared_views>, Failure>{std::cref(*picture.prepared)}
                            : failure(Cause::invalid, "the picture was not prepared since it was made or changed");
}

// --- [RESULTS]

auto writable(const vector_picture& picture, std::span<const id<MTLTexture>> targets) -> std::expected<void, Failure> {
    constexpr std::array identity_formats{MTLPixelFormatR32Uint, MTLPixelFormatRG32Uint, MTLPixelFormatRGBA32Uint};
    auto given = targets | std::views::filter([](id<MTLTexture> target) static { return target != nil; });
    const auto written = [&](id<MTLTexture> target) { return target.device == picture.executor.queue().device() && (target.usage & MTLTextureUsageShaderWrite) != 0U; };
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

auto draw(vector_picture& picture, const vector_results& results, std::invocable<std::span<const Operation>> auto perform) -> std::expected<void, Failure> {
    const auto [color, inks, later_inks, coverage, distance, multichannel_distance, stroke, identity] = results;
    const std::array<id<MTLTexture>, result_count> targets{color, inks, later_inks, coverage, distance, multichannel_distance, stroke, identity};
    return writable(picture, targets).and_then([&] { return views_of(picture); }).and_then([&](const Prepared_views& views) {
        auto resources = views.resources;
        std::ranges::transform(targets, resources.begin(), [](id<MTLTexture> target) static { return Bound{.resource = target}; });
        const auto wanted = std::ranges::fold_left(
            std::views::indices(targets.size()) | std::views::filter([&](std::size_t role) { return targets[role] != nil; }) | std::views::transform(role_bit), std::uint64_t{}, std::bit_or{});
        const id<MTLTexture> first = *std::ranges::find_if(targets, [](id<MTLTexture> target) static { return target != nil; });
        return drawn(picture, views, {static_cast<std::uint32_t>(first.width), static_cast<std::uint32_t>(first.height)}, wanted).and_then([&](const std::vector<std::byte>& plan) {
            const auto operation = operation_of(picture, plan, resources);
            return std::invoke(perform, std::span{&operation, 1UZ});
        });
    });
}

// --- [BLENDING]

auto pipeline(vector_picture& picture, const scheduling_pass& pass, const vector_attachments& attachments, bool latest) -> std::expected<id<MTLRenderPipelineState>, Failure> {
    const auto& queue = picture.executor.queue();
    const auto colored = [&](auto* descriptor) {
        std::ranges::for_each(std::views::indices(NSUInteger{vector_color_limit}), [&](NSUInteger index) {
            descriptor.colorAttachments[index].pixelFormat = static_cast<MTLPixelFormat>(std::span{attachments.color_formats}[index]);
            descriptor.colorAttachments[index].writeMask = index == 0U ? MTLColorWriteMaskAll : MTLColorWriteMaskNone;
        });
        descriptor.rasterSampleCount = std::max(attachments.sample_count, 1U);
        descriptor.label = @(pass.function);
    };
    const auto earlier = [&](NSError* __autoreleasing* error) {
        const auto found = [&](const char* name) { return [queue.library(name) newFunctionWithName:@(name)]; };
        MTLRenderPipelineDescriptor* const descriptor = [MTLRenderPipelineDescriptor new];
        colored(descriptor);
        descriptor.vertexFunction = found(pass.draw->vertex);
        descriptor.fragmentFunction = found(pass.function);
        descriptor.depthAttachmentPixelFormat = static_cast<MTLPixelFormat>(attachments.depth_format);
        descriptor.stencilAttachmentPixelFormat = static_cast<MTLPixelFormat>(attachments.stencil_format);
        return [queue.device() newRenderPipelineStateWithDescriptor:descriptor error:error];
    };
    const auto recent = [&](NSError* __autoreleasing* error) {
        const auto found = [&](const char* name) {
            MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
            function.library = queue.library(name);
            function.name = @(name);
            return function;
        };
        MTL4RenderPipelineDescriptor* const descriptor = [MTL4RenderPipelineDescriptor new];
        colored(descriptor);
        descriptor.vertexFunctionDescriptor = found(pass.draw->vertex);
        descriptor.fragmentFunctionDescriptor = found(pass.function);
        return [queue.compiler() newRenderPipelineStateWithDescriptor:descriptor compilerTaskOptions:nil error:error];
    };
    const std::tuple key{std::string{pass.function}, latest, std::bit_cast<std::array<std::uint32_t, sizeof(vector_attachments) / sizeof(std::uint32_t)>>(attachments)};
    const auto known = picture.pipelines.find(key);
    const auto make = [&] {
        const bool present = queue.library(pass.function) != nil && queue.library(pass.draw->vertex) != nil;
        NSError* error = nil;
        const id<MTLRenderPipelineState> made = !present ? nil : latest ? recent(&error) : earlier(&error);
        return required<id<MTLRenderPipelineState>>(made, error, "no pipeline for these attachments").transform([&](id<MTLRenderPipelineState> state) {
            picture.pipelines.emplace(key, state);
            return state;
        });
    };
    return known != picture.pipelines.end() ? std::expected<id<MTLRenderPipelineState>, Failure>{known->second} : make();
}

auto tile_draws(vector_picture& picture, const Prepared_views& views, const scheduling_plan& plan, const vector_attachments& attachments, bool latest)
    -> std::expected<std::vector<Tile_draw>, Failure> {
    auto storing = storing_of(picture);
    const auto buffers = resources_of(plan) | std::views::transform([&](const scheduling_resource& content)->id<MTLBuffer> _Nullable {
        const bool own = content.kind == scheduling_resource_kind_buffer;
        return !own ? nil : content.source == scheduling_source_scratch ? storing.room<std::byte>(content.bytes) : static_cast<id<MTLBuffer>>(views.resources[content.role].resource);
    }) | std::ranges::to<std::vector<id<MTLBuffer>>>();
    const auto slot = [&](const scheduling_argument& argument) {
        const bool stated = argument.kind == scheduling_argument_kind_record;
        const id<MTLBuffer> named = argument.resource != 0U ? buffers[argument.resource - 1U] : nil;
        return Bound_slot{
            .stage = argument.stage,
            .index = argument.slot,
            .buffer = stated ? storing.copy(viewed(static_cast<const std::byte*>(argument.bytes), argument.size)) : named,
            .offset = stated ? 0U : argument.offset
        };
    };
    const auto placed = [&](const scheduling_pass& pass) -> std::expected<Tile_draw, Failure> {
        return pass.draw == nullptr ? failure(Cause::unsupported, "a pass of the blend draws nothing") : pipeline(picture, pass, attachments, latest).transform([&](id<MTLRenderPipelineState> state) {
            return Tile_draw{
                .state = state, .slots = viewed(pass.arguments, pass.argument_count) | std::views::transform(slot) | std::ranges::to<std::vector>(), .corners = pass.grid[0], .tiles = pass.grid[1]
            };
        });
    };
    return traverse(viewed(plan.passes, plan.pass_count), placed).and_then([&](std::vector<Tile_draw> draws) { return storing.outcome.transform([&] { return std::move(draws); }); });
}

auto encode(const vector_picture& picture, const Prepared_views& views, std::span<const Tile_draw> draws, auto encoder, const auto& bind) -> id<MTLDepthStencilState> {
    const auto [width, height] = views.page();
    const id<MTLDepthStencilState> untested = [picture.executor.queue().device() newDepthStencilStateWithDescriptor:[MTLDepthStencilDescriptor new]];
    [encoder setDepthStencilState:untested];
    [encoder setViewport:MTLViewport{.originX = 0.0, .originY = 0.0, .width = static_cast<double>(width), .height = static_cast<double>(height), .znear = 0.0, .zfar = 1.0}];
    [encoder setCullMode:MTLCullModeNone];
    [encoder setTriangleFillMode:MTLTriangleFillModeFill];
    std::ranges::for_each(draws, [&](const Tile_draw& draw) {
        [encoder setRenderPipelineState:draw.state];
        std::ranges::for_each(draw.slots | std::views::filter([](const Bound_slot& slot) static { return slot.buffer != nil; }), bind);
        [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0U vertexCount:draw.corners instanceCount:draw.tiles];
    });
    return untested;
}

auto buffers_of(std::span<const Tile_draw> draws) -> std::vector<id<MTLBuffer>> {
    return draws
           | std::views::transform(&Tile_draw::slots)
           | std::views::join
           | std::views::transform([](const Bound_slot& slot) static { return graphics::scheduling::filled(slot.buffer); })
           | std::views::join
           | std::ranges::to<std::vector<id<MTLBuffer>>>();
}

auto encoded(const vector_picture& picture, const Prepared_views& views, std::span<const Tile_draw> draws, id<MTLRenderCommandEncoder> encoder) -> std::expected<id<NSObject>, Failure> {
    std::ranges::for_each(picture.images, [&](id<MTLTexture> image) { [encoder useResource:image usage:MTLResourceUsageRead stages:MTLRenderStageFragment]; });
    const auto untested = encode(picture, views, draws, encoder, [&](const Bound_slot& slot) {
        slot.stage == scheduling_stage_vertex ? [encoder setVertexBuffer:slot.buffer offset:slot.offset atIndex:slot.index]
                                              : [encoder setFragmentBuffer:slot.buffer offset:slot.offset atIndex:slot.index];
    });
    return kept(std::tuple{std::vector(draws.begin(), draws.end()), picture.images, untested});
}

auto encoded(const vector_picture& picture, const Prepared_views& views, std::span<const Tile_draw> draws, id<MTL4RenderCommandEncoder> encoder) -> std::expected<id<NSObject>, Failure> {
    const auto device = picture.executor.queue().device();
    const auto table = [&](MTLRenderStages) {
        MTL4ArgumentTableDescriptor* const slots = [MTL4ArgumentTableDescriptor new];
        slots.maxBufferBindCount = graphics::scheduling::buffer_slots;
        NSError* error = nil;
        const id<MTL4ArgumentTable> made = [device newArgumentTableWithDescriptor:slots error:&error];
        return required<id<MTL4ArgumentTable>>(made, error, "no argument table", Cause::out_of_memory);
    };
    const auto resident = [&] {
        NSError* error = nil;
        const id<MTLResidencySet> made = [device newResidencySetWithDescriptor:[MTLResidencySetDescriptor new] error:&error];
        return required<id<MTLResidencySet>>(made, error, "no residency set", Cause::out_of_memory);
    };
    constexpr std::array stages{MTLRenderStageVertex, MTLRenderStageFragment};
    return traverse(stages, table).and_then([&](const std::vector<id<MTL4ArgumentTable>>& tables) {
        return resident().transform([&](id<MTLResidencySet> set) {
            std::ranges::for_each(buffers_of(draws), [&](id<MTLBuffer> buffer) { [set addAllocation:buffer]; });
            std::ranges::for_each(picture.images, [&](id<MTLTexture> image) { [set addAllocation:image]; });
            [set commit];
            [encoder.commandBuffer useResidencySet:set];
            std::ranges::for_each(std::views::zip(tables, stages), [&](const auto& row) { [encoder setArgumentTable:std::get<0>(row) atStages:std::get<1>(row)]; });
            const auto untested = encode(picture, views, draws, encoder, [&](const Bound_slot& slot) {
                [tables[slot.stage == scheduling_stage_vertex ? 0U : 1U] setAddress:slot.buffer.gpuAddress + slot.offset atIndex:slot.index];
            });
            return kept(std::tuple{std::vector(draws.begin(), draws.end()), tables, set, untested});
        });
    });
}

auto blend(vector_picture& picture, const vector_attachments& attachments, id<NSObject> encoder) -> std::expected<id<NSObject>, Failure> {
    const bool latest = [encoder conformsToProtocol:@protocol(MTL4RenderCommandEncoder)];
    return views_of(picture).and_then([&](const Prepared_views& views) {
        return drawn(picture, views, views.page(), role_bit(vector_picture_role_color), true)
            .and_then([&](const std::vector<std::byte>& plan) { return tile_draws(picture, views, plan_of(plan), attachments, latest); })
            .and_then([&](const std::vector<Tile_draw>& draws) {
                return latest ? encoded(picture, views, draws, static_cast<id<MTL4RenderCommandEncoder>>(encoder)) : encoded(picture, views, draws, static_cast<id<MTLRenderCommandEncoder>>(encoder));
            });
    });
}

}

// --- [BOUNDARY] ------------------------------------------------------------------------

auto vector_picture_create(graphics_session* session, const vector_drawing* drawing, vector_picture* _Nullable* _Nonnull picture, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& executor = session->executor;
        return images_of(executor, *drawing).and_then([&](std::vector<id<MTLTexture>> images) {
            packed_float4 changed{};
            return copied(executor, *drawing, nil, changed).transform([&](id<MTLBuffer> block) { *picture = new vector_picture{.executor = executor, .drawing = block, .images = std::move(images)}; });
        });
    });
}

auto vector_picture_update(vector_picture* picture, const vector_drawing* drawing, packed_float4* _Nullable changed, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        return images_of(picture->executor, *drawing).and_then([&](std::vector<id<MTLTexture>> images) {
            packed_float4 moved{};
            return copied(picture->executor, *drawing, picture->drawing, moved).transform([&](id<MTLBuffer> block) {
                const bool same = std::bit_cast<std::array<float, 4>>(moved) == std::array<float, 4>{};
                picture->prepared = same ? std::exchange(picture->prepared, std::nullopt) : std::nullopt;
                picture->drawing = same ? picture->drawing : block;
                picture->images = std::move(images);
                std::ranges::for_each(borrowed(changed), [&](packed_float4& into) { into = moved; });
            });
        });
    });
}

auto vector_picture_prepare(const vector_preparation* _Nullable pictures, size_t count, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto stated = viewed(pictures, count);
        return stated.empty() ? std::expected<void, Failure>{} : prepared(stated);
    });
}

auto vector_picture_draw(
    vector_picture* picture, const vector_results* results, scheduling_commands* _Nullable commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto& executor = picture->executor;
        id<NSObject> held = nil;
        const auto run = [&](std::span<const Operation> operations) { return executor.run(operations); };
        const auto record = [&](std::span<const Operation> operations) {
            return valid({{.holds = retained != nullptr || [commands->current conformsToProtocol:@protocol(MTLCommandBuffer)],
                             .reason = "commands other than a Metal 3 command buffer need a place for what they retain"}})
                .and_then([&] { return executor.record(operations, *commands, held); });
        };
        const auto outcome = commands == nullptr ? draw(*picture, *results, run) : draw(*picture, *results, record);
        hand(retained, held);
        return outcome;
    });
}

auto vector_picture_blend(
    vector_picture* picture, const vector_attachments* attachments, METAL_OBJECT(NSObject) encoder, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const bool earlier = [encoder conformsToProtocol:@protocol(MTLRenderCommandEncoder)];
        const auto blended = valid({{.holds = earlier || [encoder conformsToProtocol:@protocol(MTL4RenderCommandEncoder)], .reason = "a picture is blended into an open render encoder"},
                                       {.holds = earlier || retained != nullptr, .reason = "a Metal 4 encoder needs a place for what it retains"},
                                       {.holds = attachments->color_formats[0] != 0U, .reason = "a picture is blended over the first color attachment"}})
                                 .and_then([&] { return blend(*picture, *attachments, encoder); });
        hand(retained, blended.value_or(nil));
        return blended.transform([](id<NSObject>) static {});
    });
}

auto vector_picture_destroy(vector_picture* _Nullable picture) noexcept -> void { std::default_delete<vector_picture>{}(picture); }

#pragma clang assume_nonnull end
