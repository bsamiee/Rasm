#import <Foundation/Foundation.h>
#import <Metal/MTLCommandBuffer.h>

#include <algorithm>
#include <span>
#include <vector>

#include "graphics/materials/bake.hpp"
#include "graphics/scheduling/pace.h"
#include "graphics/scheduling/queue.h"
#include "graphics/scheduling/queue.hpp"

using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Step;

namespace graphics::materials {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Bake::record(const material_window& window, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    const auto& library = *stages.program->library;
    std::vector<Step> steps{};
    bool lasting{};
    const auto gathered = [&] {
        recorder.send = [&](std::span<const Step> given) -> std::expected<void, Failure> {
            steps.append_range(given);
            return {};
        };
        return steps_.gather().transform([&](bool found) { lasting = found; });
    };
    const auto sent = [&] {
        std::ranges::for_each(scheduling::filled(stages.program->backing), [&](id backing) {
            [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
                static_cast<void>(backing);
            }];
        });
        scheduling_commands lent{.current = commands, .longest = static_cast<double>(scheduling_pace_resolve(pace_).command)};
        return library.queue->encode(steps, lent).outcome.transform_error([](Failure refusal) static {
            refusal.message += refusal.cause == Cause::unsupported ? ". Write the window without a command buffer, which runs it in parts and measures every stage" : "";
            return refusal;
        });
    };
    const auto recorded = [&] {
        steps_.clear();
        const auto outcome = begin_writing(window, false).and_then([&] { return contain(gathered); }).and_then(sent);
        steps_.clear();
        request_ = {};
        lasting || !outcome ? forget() : stop();
        return outcome;
    };
    return commands.device != library.device()                ? failure(Cause::invalid, "the command buffer and the bake use different devices")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "the bake requires a command buffer still open for encoding")
                                                              : recorded();
}

}
