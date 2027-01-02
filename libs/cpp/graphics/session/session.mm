#include "session.h"

#include <algorithm>
#include <concepts>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <mach-o/getsect.h>
#include <mach-o/ldsyms.h>
#include <mach-o/loader.h>

#include "data/outcomes/borrowed.hxx"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hxx"
#include "graphics/session/interface_digest.h"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using graphics::scheduling::Bound;
using graphics::scheduling::library_of;
using graphics::scheduling::Opening;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;
using graphics::scheduling::reported;
using graphics::scheduling::shader_validation;
using graphics::scheduling::Stream;
using graphics::scheduling::valid;

// --- [TYPES] ---------------------------------------------------------------------------

struct graphics_stream final : Stream {};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto graphics_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == graphics_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto graphics_error_read(const void* error) noexcept -> graphics_fault {
    NSDictionary<NSErrorUserInfoKey, id>* const details = ((__bridge NSError*)error).userInfo;
    const auto number = [details](NSString* key) { return static_cast<NSNumber*>(details[key]); };
    const auto place = [number](NSString* key) {
        NSNumber* const held = number(key);
        return held != nil ? held.unsignedIntValue + 1U : 0U;
    };
    NSNumber* const value = number(@SCHEDULING_ERROR_VALUE_KEY);
    return {
        .operation = place(@SCHEDULING_ERROR_OPERATION_KEY), .role = place(@SCHEDULING_ERROR_ROLE_KEY), .row = place(@SCHEDULING_ERROR_ROW_KEY), .limited = value != nil ? 1U : 0U,
        .value = value.doubleValue, .least = number(@SCHEDULING_ERROR_LEAST_KEY).doubleValue, .most = number(@SCHEDULING_ERROR_MOST_KEY).doubleValue
    };
}

// --- [SESSIONS]

namespace {

auto performed(std::span<const graphics_operation> stated, std::invocable<std::span<const Operation>> auto work) {
    constexpr auto places = [](const graphics_operation& operation) static { return borrowed(operation.resources, operation.resource_count); };
    constexpr auto bound = [](const graphics_resource& given) static {
        return Bound{.resource = given.object, .offset = given.offset, .version = given.version, .passed = given.passed, .format = given.format};
    };
    const auto supplied = stated | std::views::transform(places);
    std::vector<Bound> resources;
    resources.reserve(std::ranges::fold_left(supplied, 0UZ, [](auto total, auto slots) static { return std::saturating_add(total, slots.size()); }));
    std::vector<Operation> ready;
    ready.reserve(stated.size());
    std::ranges::for_each(stated, [&](const graphics_operation& operation) {
        const auto slots = places(operation);
        resources.append_range(slots | std::views::transform(bound));
        ready.push_back(
            {.planner = operation.planner,
                .record = operation.record,
                .request = operation.request,
                .library = (__bridge id<MTLLibrary>)operation.shaders,
                .resources = std::span{resources}.last(slots.size()),
                .reached = borrowed(operation.reached, operation.reached_count) | std::ranges::to<std::vector<id<MTLAllocation>>>(),
                .stream = operation.stream});
    });
    return std::invoke(std::move(work), std::span<const Operation>{ready}).transform([&] {
        std::ranges::for_each(std::views::zip(supplied | std::views::join, resources), [](auto&& row) static {
            auto& [given, held] = row;
            const auto output = borrowed(given.object == nil && held.resource != nil ? &given : nullptr);
            std::ranges::for_each(output, [&](graphics_resource& slot) { slot.object = (__bridge id<MTLResource>)CFBridgingRetain(held.resource); });
        });
    });
}

}

auto graphics_session_open(METAL_OBJECT(MTL4CommandQueue) queue, const scheduling_opening* _Nullable opening, graphics_session* _Nullable* _Nonnull session, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        unsigned long size = 0U;
        const auto* const embedded = getsectiondata(&_mh_dylib_header, SEG_TEXT, "__metallib", &size);
        const scheduling_shaders shaders{.path = nullptr, .bytes = embedded, .size = size};
        return valid({{.holds = queue != nil, .reason = "a session needs a command queue"}})
            .and_then([&] { return Queue::open(queue, Opening::of(borrowed(opening), std::span{&shaders, 1UZ}, shader_validation(NSProcessInfo.processInfo), graphics_interface_digest)); })
            .transform([&](std::shared_ptr<Queue> opened) { *session = std::make_unique<graphics_session>(std::move(opened)).release(); });
    });
}

auto graphics_session_prepare(graphics_session* session, const graphics_operation* _Nullable operations, size_t count, double* _Nullable seconds, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return performed(borrowed(operations, count),
            [&](std::span<const Operation> stated) { return session->queue->prepare(stated).transform([&](double predicted) { std::ranges::fill(borrowed(seconds), predicted); }); });
    });
}

auto graphics_session_run(
    graphics_session* session, const graphics_operation* _Nullable operations, size_t count, const graphics_submission* _Nullable submission, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto given = borrowed(submission).value_or(graphics_submission{});
        return performed(
            borrowed(operations, count), [&](std::span<const Operation> stated) { return session->queue->run(stated, {.pace = given.pace, .cancelled = given.cancelled, .share = given.share}); });
    });
}

auto graphics_session_record(graphics_session* session,
    const graphics_operation* _Nullable operations,
    size_t count,
    scheduling_commands* commands,
    void* _Nullable* _Nullable retained,
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return reported(error, [&] {
        std::ranges::fill(borrowed(retained), nullptr);
        const auto record = [&](std::span<const Operation> stated) {
            auto written = session->queue->encode(stated, *commands);
            std::ranges::for_each(borrowed(retained), [&](void* _Nullable& into) { into = (__bridge_retained void*)written.retained; });
            return std::move(written.outcome);
        };
        return valid({{.holds = retained != nullptr || [commands->current conformsToProtocol:@protocol(MTLCommandBuffer)],
                         .reason = "commands other than a Metal 3 command buffer need a place for what they retain"}})
            .and_then([&] { return performed(borrowed(operations, count), record); });
    });
}

auto graphics_session_usage_read(const graphics_session* session) noexcept -> scheduling_usage { return session->queue->usage(); }

auto graphics_session_destroy(graphics_session* _Nullable session) noexcept -> void { std::default_delete<graphics_session>{}(session); }

// --- [SHADERS]

auto graphics_shaders_create(graphics_session* session, const scheduling_shaders* source, graphics_shaders* _Nullable* _Nonnull shaders, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return library_of(session->queue->device(), *source).transform([&](id<MTLLibrary> library) { *shaders = (__bridge_retained graphics_shaders*)library; }); });
}

auto graphics_shaders_destroy(graphics_shaders* _Nullable shaders) noexcept -> void { static_cast<void>((__bridge_transfer id<MTLLibrary>)shaders); }

// --- [STREAMS]

auto graphics_stream_create() noexcept -> graphics_stream* _Nullable {
    return graphics::scheduling::contain([] static -> std::expected<std::unique_ptr<graphics_stream>, graphics::scheduling::Failure> { return std::make_unique<graphics_stream>(); })
        .value_or(nullptr)
        .release();
}

auto graphics_stream_clear(graphics_stream* stream) noexcept -> void { stream->clear(); }

auto graphics_stream_resource_read(const graphics_stream* stream, uint32_t role) noexcept -> void* _Nullable { return (__bridge void*)stream->resource(role); }

auto graphics_stream_kept_read(const graphics_stream* stream, graphics_kept* _Nullable kept, size_t capacity) noexcept -> size_t {
    const auto pairs = stream->pairs();
    std::ranges::for_each(std::views::zip(borrowed(kept, capacity), pairs), [](auto&& row) static {
        auto& [into, pair] = row;
        into = {.object = pair.held, .bytes = pair.bytes, .identity = pair.identity, .pair = pair.number, .role = pair.role};
    });
    return pairs.size();
}

auto graphics_stream_kept_write(graphics_stream* stream, const graphics_kept* _Nullable kept, size_t count, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    constexpr auto pair_of = [](const graphics_kept& row) static { return Stream::Pair{.held = row.object, .bytes = row.bytes, .identity = row.identity, .number = row.pair, .role = row.role}; };
    return reported(error, [&] {
        const auto rows = borrowed(kept, count);
        return valid({{.holds = rows.size() == count && std::ranges::all_of(rows, [](const graphics_kept& row) static { return row.object != nil; }),
                         .reason = "each kept frame needs a Metal resource",
                         .control = "kept"}})
            .transform([&] { stream->resume(rows | std::views::transform(pair_of) | std::ranges::to<std::vector>()); });
    });
}

auto graphics_stream_destroy(graphics_stream* _Nullable stream) noexcept -> void { std::default_delete<graphics_stream>{}(stream); }

#pragma clang assume_nonnull end
