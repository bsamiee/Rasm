#include "session.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>

#include <algorithm>
#include <expected>
#include <functional>
#include <iterator>
#include <memory>
#include <new>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "graphics/scheduling/operations.hpp"
#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/session/interface_digest.h"

#pragma clang assume_nonnull begin

using graphics::scheduling::Bound;
using graphics::scheduling::Cause;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Operation;
using graphics::scheduling::Queue;
using graphics::scheduling::reported;
using graphics::scheduling::valid;
using graphics::scheduling::viewed;

// --- [TYPES] ---------------------------------------------------------------------------

struct graphics_shaders {
    id<MTLLibrary> library;
};

struct graphics_stream {
    graphics::scheduling::Stream frames{};
};

// --- [VALUES] --------------------------------------------------------------------------

namespace {

constexpr unsigned char embedded[]{
#embed "rasm-graphics.metallib"
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

template <std::invocable<std::span<const Operation>> Work>
auto performed(std::span<const graphics_operation> stated, Work work) -> std::invoke_result_t<Work, std::span<const Operation>> {
    constexpr auto bound = [](const graphics_resource& given) static {
        return Bound{.resource = given.object, .offset = given.offset, .version = given.version, .passed = given.passed, .format = given.format};
    };
    constexpr auto entered = [](const graphics_operation& operation, std::vector<Bound>& resources) static {
        return Operation{
            .planner = operation.planner,
            .record = operation.record,
            .request = operation.request,
            .library = operation.shaders != nullptr ? operation.shaders->library : nil,
            .resources = resources,
            .reached = viewed(operation.reached, operation.reached_count) | std::ranges::to<std::vector<id<MTLAllocation>>>(),
            .stream = operation.stream != nullptr ? &operation.stream->frames : nullptr
        };
    };
    constexpr auto handed = [](graphics_resource& given, const Bound& made) static {
        given.object = given.object == nil && made.resource != nil ? (__bridge id<MTLResource>)(__bridge_retained void*)made.resource : given.object;
    };
    constexpr auto resources_of = [](const graphics_operation& operation) static { return viewed(operation.resources, operation.resource_count); };
    auto resources = stated
                     | std::views::transform([&](const graphics_operation& operation) { return resources_of(operation) | std::views::transform(bound) | std::ranges::to<std::vector>(); })
                     | std::ranges::to<std::vector>();
    const auto ready = std::views::zip_transform(entered, stated, resources) | std::ranges::to<std::vector>();
    return std::invoke(std::move(work), std::span{ready}).transform([&](auto... made) {
        std::ranges::for_each(std::views::zip(stated, resources), [&](const auto& row) -> void {
            const auto& [operation, places] = row;
            std::ranges::for_each(std::views::zip(resources_of(operation), places), [&](const auto& pair) -> void { handed(std::get<0>(pair), std::get<1>(pair)); });
        });
        return (made, ...);
    });
}

}

auto graphics_interface_verify(uint64_t digest) noexcept -> scheduling_status { return digest == graphics_interface_digest ? scheduling_status_done : scheduling_status_unsupported; }

auto graphics_error_read(const void* error) noexcept -> graphics_fault {
    NSDictionary<NSErrorUserInfoKey, id>* const details = ((__bridge NSError*)error).userInfo;
    const auto number = [details](NSString* key) { return static_cast<NSNumber*>(details[key]); };
    const auto place = [number](NSString* key) {
        NSNumber* const held = number(key);
        return held != nil ? held.unsignedIntValue + 1U : 0U;
    };
    return {
        .operation = place(@SCHEDULING_ERROR_OPERATION_KEY), .role = place(@SCHEDULING_ERROR_ROLE_KEY), .row = place(@SCHEDULING_ERROR_ROW_KEY),
        .limited = number(@SCHEDULING_ERROR_VALUE_KEY) != nil ? 1U : 0U, .value = number(@SCHEDULING_ERROR_VALUE_KEY).doubleValue, .least = number(@SCHEDULING_ERROR_LEAST_KEY).doubleValue,
        .most = number(@SCHEDULING_ERROR_MOST_KEY).doubleValue
    };
}

// --- [SESSION]

auto graphics_session_open(METAL_OBJECT(MTL4CommandQueue) queue, const graphics_opening* _Nullable opening, graphics_session* _Nullable* _Nonnull session, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto given = opening != nullptr ? *opening : graphics_opening{};
        const scheduling_shaders shaders{.path = nullptr, .bytes = std::data(embedded), .size = std::size(embedded)};
        return valid({{.holds = queue != nil, .reason = "a session needs a command queue"}})
            .and_then([&] { return Queue::open(queue, {.shaders = std::span{&shaders, 1UZ}, .archives = given.archives != nullptr ? given.archives : "", .memory = given.memory}); })
            .transform([&](std::shared_ptr<Queue> opened) { *session = std::make_unique<graphics_session>(graphics::scheduling::Executor{std::move(opened), given.prepared_limit}).release(); });
    });
}

auto graphics_session_prepare(graphics_session* session, const graphics_operation* operations, size_t count, double* _Nullable seconds, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return performed(viewed(operations, count), [&](std::span<const Operation> stated) { return session->executor.prepare(stated); }).transform([&](double predicted) {
            std::ranges::for_each(viewed(seconds, 1U), [predicted](double& into) { into = predicted; });
        });
    });
}

auto graphics_session_run(graphics_session* session, const graphics_operation* operations, size_t count, const graphics_submission* _Nullable submission, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        const auto given = submission != nullptr ? *submission : graphics_submission{};
        return performed(
            viewed(operations, count), [&](std::span<const Operation> stated) { return session->executor.run(stated, {.pace = given.pace, .cancelled = given.cancelled, .share = given.share}); });
    });
}

auto graphics_session_record(
    graphics_session* session, const graphics_operation* operations, size_t count, scheduling_commands* commands, void* _Nullable* _Nullable retained, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        id<NSObject> held = nil;
        const auto record = [&](std::span<const Operation> stated) {
            const auto written = session->executor.record(stated, *commands);
            held = written.retained;
            return written.outcome;
        };
        const auto outcome = valid({{.holds = retained != nullptr || [commands->current conformsToProtocol:@protocol(MTLCommandBuffer)],
                                       .reason = "commands other than a Metal 3 command buffer need a place for what they retain"}})
                                 .and_then([&] { return performed(viewed(operations, count), record); });
        std::ranges::for_each(viewed(retained, 1U), [&](void* _Nullable& into) { into = (__bridge_retained void*)held; });
        return outcome;
    });
}

auto graphics_session_usage_read(const graphics_session* session) noexcept -> scheduling_usage { return session->executor.queue().usage(); }

auto graphics_session_close(graphics_session* _Nullable session) noexcept -> void { std::default_delete<graphics_session>{}(session); }

// --- [SHADERS]

auto graphics_shaders_create(graphics_session* session, const scheduling_shaders* source, graphics_shaders* _Nullable* _Nonnull shaders, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return reported(error, [&] { return session->executor.queue().add(*source).transform([&](id<MTLLibrary> library) { *shaders = std::make_unique<graphics_shaders>(library).release(); }); });
}

auto graphics_shaders_destroy(graphics_shaders* _Nullable shaders) noexcept -> void { std::default_delete<graphics_shaders>{}(shaders); }

// --- [STREAMS]

auto graphics_stream_create() noexcept -> graphics_stream* _Nullable { return new(std::nothrow) graphics_stream{}; }

auto graphics_stream_clear(graphics_stream* stream) noexcept -> void { stream->frames.clear(); }

auto graphics_stream_resource_read(const graphics_stream* stream, uint32_t role) noexcept -> void* _Nullable { return (__bridge void*)stream->frames.resource(role); }

auto graphics_stream_destroy(graphics_stream* _Nullable stream) noexcept -> void { std::default_delete<graphics_stream>{}(stream); }

#pragma clang assume_nonnull end
