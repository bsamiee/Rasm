#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLComputeCommandEncoder.h>

#include <algorithm>
#include <cmath>
#include <utility>
#include <vector>

#include "bake.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/scheduling/schedule.hpp"

using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::Pass;

// --- [OPERATIONS] ----------------------------------------------------------------------

auto material_bake::record(const material_window& window, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    const auto& library = *stages.program->library;
    auto& pipelines = library.machine->pipelines();
    std::vector<Pass> passes{};
    bool lasting{};
    const auto gathered = [&] {
        recorder.send = [&](const Pass& pass) -> std::expected<void, Failure> {
            passes.push_back(pass);
            return {};
        };
        return data::outcomes::iterate(steps_.size(), [&](std::size_t) -> std::expected<std::optional<std::size_t>, Failure> {
            const auto run = [&] {
                const auto step = std::move(steps_.front());
                steps_.pop_front();
                step.run();
                lasting = lasting || step.lasts;
                return recorder.storing.outcome.transform([&] { return std::optional{steps_.size()}; });
            };
            return steps_.empty() ? std::expected<std::optional<std::size_t>, Failure>{std::nullopt} : run();
        }).transform([](std::size_t) static {});
    };
    const auto dispatch = [&](id<MTLComputeCommandEncoder> encoder) {
        const id backing = stages.program->backing;
        NSMutableSet<id<MTLAllocation>>* const retained = commands.retainedReferences ? nil : [NSMutableSet new];
        const auto consumers = graphics::scheduling::filled(backing != nil || retained != nil ? commands : nil);
        std::ranges::for_each(consumers, [&](id<MTLCommandBuffer> consumer) {
            [consumer addCompletedHandler:^(id<MTLCommandBuffer>) {
                static_cast<void>(retained);
                static_cast<void>(backing);
            }];
        });
        return graphics::scheduling::encoded(pipelines, passes, encoder, retained);
    };
    const auto sent = [&] -> std::expected<void, Failure> {
        const auto taken = graphics::scheduling::load(pipelines, passes, pace_);
        return std::isinf(taken) ? failure(Cause::invalid, "a stage of this bake has never run, so its time is unknown. Write a window without a command buffer first")
               : taken > 1.0     ? failure(Cause::invalid, std::format("the window needs {:.2f} times the time budget of one command", taken))
                                 : graphics::scheduling::with_encoder([commands computeCommandEncoder], "the command buffer opened no encoder", dispatch);
    };
    const auto recorded = [&] {
        steps_.clear();
        const auto outcome = begin_writing(window).and_then([&] { return contain(gathered); }).and_then(sent);
        steps_.clear();
        request_ = {};
        lasting || !outcome ? forget() : stop();
        return outcome;
    };
    return commands.device != library.device()                ? failure(Cause::invalid, "the command buffer and the bake use different devices")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "the bake requires a command buffer still open for encoding")
                                                              : recorded();
}
