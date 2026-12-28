#pragma once

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <objc/objc.h>

#include <chrono>
#include <concepts>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <memory>
#include <optional>
#include <span>
#include <string>
#include <type_traits>
#include <utility>

#include "outcome.hpp"
#include "pace.h"
#include "pipelines.hpp"
#include "schedule.hpp"
#include "status.h"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

// --- [TYPES] ---------------------------------------------------------------------------

struct Opening {
    std::span<const scheduling_shaders> shaders{};
    std::span<const id<MTLLibrary>> libraries{};
    std::filesystem::path archives{};
    std::optional<std::uint64_t> layout{};
    scheduling_memory memory{};
};

struct Submission {
    scheduling_pace pace{};
    id<NSObject> _Nullable retained{};
    const std::uint32_t* _Nullable cancelled{};
    double* _Nullable share{};
    std::uint64_t memory{};
};

struct Built {
    id<MTLComputePipelineState> state;
    std::optional<std::chrono::duration<double>> took{};
};

class Queue {
public:
    static auto open(id<MTL4CommandQueue> queue, const Opening& opening) -> std::expected<std::shared_ptr<Queue>, Failure>;

    auto device() const -> id<MTLDevice> { return machine_->device(); }

    auto compiler() const -> id<MTL4Compiler> { return machine_->pipelines().compiler(); }

    auto memory() const -> Memory { return {device(), memory_}; }

    auto usage() const -> scheduling_usage { return machine_->usage(); }

    auto add(const scheduling_shaders& shaders) const -> std::expected<id<MTLLibrary>, Failure>;

    auto library(const std::string& function) const -> id<MTLLibrary> _Nullable { return machine_->pipelines().library(function); }

    auto begin(std::span<const Kernel> kernels) const -> void;

    auto built(const Kernel& kernel) const -> std::optional<Built>;

    auto prepare(std::span<const Kernel> kernels, std::optional<const std::uint32_t&> cancelled = {}) const -> std::expected<void, Failure>;

    auto pipeline(const Kernel& kernel) const -> std::expected<id<MTLComputePipelineState>, Failure>;

    auto demand(std::span<const Step> steps) const -> std::expected<Demand, Failure>;

    auto prepare(std::span<const Step> steps, const Submission& submission = {}) const -> std::expected<Demand, Failure>;

    template <std::invocable<Schedule&> Record>
    auto submit(Record record, const Submission& submission = {}) const -> std::invoke_result_t<Record, Schedule&> {
        Schedule schedule{
            *machine_,
            queue_,
            submission.pace,
            submission.retained,
            {.cancelled = submission.cancelled, .share = submission.share},
            submission.memory > 0U ? std::optional{submission.memory} : std::nullopt
        };
        auto recorded = contain([&] { return std::invoke(std::move(record), schedule); });
        return schedule.finish(recorded ? std::expected<void, Failure>{} : std::unexpected{recorded.error()}).and_then([&] { return std::move(recorded); });
    }

    auto encode(std::span<const Step> steps, id<NSObject> commands, scheduling_pace pace = {}) const -> std::expected<id<NSObject> _Nullable, Failure>;

private:
    struct Lending;

    Queue(id<MTL4CommandQueue> queue, std::unique_ptr<Machine> machine, scheduling_memory memory, std::shared_ptr<Lending> lending)
        : queue_{queue}, machine_{std::move(machine)}, memory_{memory}, lending_{std::move(lending)} {}

    id<MTL4CommandQueue> queue_;
    std::unique_ptr<Machine> machine_;
    scheduling_memory memory_;
    std::shared_ptr<Lending> lending_;
};

}

#pragma clang assume_nonnull end
