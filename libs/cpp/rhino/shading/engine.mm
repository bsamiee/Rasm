#include "engine.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <os/log.h>

#include <array>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <filesystem>
#include <memory>
#include <mutex>
#include <span>
#include <utility>

#include "graphics/scheduling/outcome.hpp"
#include "graphics/scheduling/pipelines.hpp"
#include "graphics/scheduling/schedule.hpp"
#include "pixels.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/viewport/passes.hpp"

namespace rhino::shading {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto archive = std::to_array<std::uint8_t>({
#embed "rasm-rhino-shading.metallib"
});

// --- [OPERATIONS] ----------------------------------------------------------------------

auto raster_state(const graphics::scheduling::Pipelines& pipelines, id<MTLLibrary> library, NSString* fragment) -> std::expected<id<MTLRenderPipelineState>, graphics::scheduling::Failure> {
    const auto named = [library](NSString* name) {
        MTL4LibraryFunctionDescriptor* const function = [MTL4LibraryFunctionDescriptor new];
        function.library = library;
        function.name = name;
        return function;
    };
    MTL4RenderPipelineDescriptor* const description = [MTL4RenderPipelineDescriptor new];
    description.vertexFunctionDescriptor = named(@"rhino_shading_place");
    description.fragmentFunctionDescriptor = named(fragment);
    description.inputPrimitiveTopology = MTLPrimitiveTopologyClassTriangle;
    description.colorAttachments[0].pixelFormat = MTLPixelFormatR32Uint;
    NSError* error = nil;
    const auto state = [pipelines.compiler() newRenderPipelineStateWithDescriptor:description compilerTaskOptions:nil error:&error];
    return graphics::scheduling::required<id<MTLRenderPipelineState>>(state, error, "no pipeline finds the visible surfaces");
}

auto nearest_state(id<MTLDevice> device) -> id<MTLDepthStencilState> {
    MTLDepthStencilDescriptor* const description = [MTLDepthStencilDescriptor new];
    description.depthCompareFunction = MTLCompareFunctionLess;
    description.depthWriteEnabled = YES;
    return [device newDepthStencilStateWithDescriptor:description];
}

}

auto refusal_of(const graphics::scheduling::Failure& failure) -> values::Rhino_error {
    os_log_error(OS_LOG_DEFAULT, "surface shading: %{public}s", failure.message.c_str());
    switch (failure.cause) {
    case graphics::scheduling::Cause::invalid:
        return values::Rhino_error::invalid;
    case graphics::scheduling::Cause::missing:
        return values::Rhino_error::missing;
    case graphics::scheduling::Cause::unsupported:
        return values::Rhino_error::unsupported;
    case graphics::scheduling::Cause::out_of_memory:
        return values::Rhino_error::out_of_memory;
    case graphics::scheduling::Cause::failed:
    case graphics::scheduling::Cause::endless:
    case graphics::scheduling::Cause::diverged:
        return values::Rhino_error::failed;
    }
    __builtin_verbose_trap("shading", "cause outside Cause");
}

// --- [ENGINE]

Engine::Engine(
    std::unique_ptr<graphics::scheduling::Machine> machine, id<MTL4CommandQueue> queue, id<MTLLibrary> library, std::array<id<MTLRenderPipelineState>, 2> raster, id<MTLDepthStencilState> nearest)
    : machine_{std::move(machine)}, queue_{queue}, library_{library}, raster_{raster}, nearest_{nearest}, pipelines_{queue.device}, place_{[library newFunctionWithName:@"rhino_shading_place"]} {}

auto Engine::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Engine>, values::Rhino_error> {
    return viewport::load_library(device, archive).and_then([device](id<MTLLibrary> library) {
        return graphics::scheduling::Pipelines::open(device)
            .and_then([&](std::unique_ptr<graphics::scheduling::Pipelines> pipelines) {
                return pipelines->add(library)
                    .and_then([&] { return raster_state(*pipelines, library, @"rhino_shading_visible"); })
                    .and_then([&](id<MTLRenderPipelineState> whole) {
                        return raster_state(*pipelines, library, @"rhino_shading_visible_cut").transform([&](id<MTLRenderPipelineState> cut) { return std::array{whole, cut}; });
                    })
                    .and_then([&](std::array<id<MTLRenderPipelineState>, 2> raster) {
                        return graphics::scheduling::Machine::open(std::move(pipelines)).and_then([&](std::unique_ptr<graphics::scheduling::Machine> machine) {
                            return graphics::scheduling::required<id<MTL4CommandQueue>>([device newMTL4CommandQueue], nil, "the device opened no command queue")
                                .transform([&](id<MTL4CommandQueue> queue) { return std::shared_ptr<Engine>{new Engine{std::move(machine), queue, library, raster, nearest_state(device)}}; });
                        });
                    });
            })
            .transform_error(refusal_of);
    });
}

auto Engine::stage(const Appearance& appearance) -> std::expected<viewport::Stage, values::Rhino_error> {
    const std::unique_lock held{gate_};
    const auto found = fragments_.find(appearance);
    const auto specialized = [&] {
        MTLFunctionConstantValues* const constants = [MTLFunctionConstantValues new];
        [constants setConstantValues:appearance.channels.data() type:MTLDataTypeUInt4 withRange:NSMakeRange(rhino_shading_constant_channels, appearance.channels.size() / 4UZ)];
        [constants setConstantValue:&appearance.cut type:MTLDataTypeBool atIndex:rhino_shading_constant_cuts];
        [constants setConstantValue:&appearance.translucent type:MTLDataTypeBool atIndex:rhino_shading_constant_translucent];
        [constants setConstantValue:&appearance.finished type:MTLDataTypeBool atIndex:rhino_shading_constant_finished];
        NSError* error = nil;
        const id<MTLFunction> made = [library_ newFunctionWithName:@"rhino_shading_composite" constantValues:constants error:&error];
        return graphics::scheduling::required<id<MTLFunction>>(made, error, "no composite takes these maps").transform_error(refusal_of).transform([&](id<MTLFunction> function) {
            return fragments_.emplace(appearance, function).first->second;
        });
    };
    const auto fragment = found != fragments_.end() ? std::expected<id<MTLFunction>, values::Rhino_error>{found->second} : specialized();
    return fragment.transform([&](id<MTLFunction> function) { return viewport::Stage{.vertex = place_, .fragment = function}; });
}

}
