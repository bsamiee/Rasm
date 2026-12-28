#include "shaders.hpp"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#include <magic_enum/magic_enum.hpp>
#include <simd/packed.h>
#include <simd/vector_types.h>

#include <algorithm>
#include <array>
#include <expected>
#include <functional>
#include <memory>
#include <span>
#include <string_view>
#include <tuple>
#include <utility>

#include "rhino/arguments.hpp"
#include "rhino/errors.hpp"
#include "rhino/viewport/passes.hpp"
#include "rhino/widgets/lists/scenes.hpp"
#include "uniforms.hpp"
#include "views.hpp"

namespace rhino::widgets {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto shaders_on(Scene& state, id<MTLDevice> device) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error> {
    const bool ready = state.shaders && state.shaders->pipelines().device() == device;
    return ready ? std::expected<std::shared_ptr<Shaders>, values::Rhino_error>{state.shaders} : Shaders::open(device).transform([&state](std::shared_ptr<Shaders> opened) {
        state.shaders = std::move(opened);
        return state.shaders;
    });
}

}

// --- [LIBRARY]

Shaders::Shaders(id<MTLDevice> device, std::array<id<MTLFunction>, magic_enum::enum_count<Entry>()> functions)
    : functions_{functions}, pipelines_{device} {}

auto Shaders::open(id<MTLDevice> device) -> std::expected<std::shared_ptr<Shaders>, values::Rhino_error> {
    return viewport::library_of(device).and_then([device](id<MTLLibrary> library) {
        const auto load = [library](Entry entry) {
            const std::string_view name = magic_enum::enum_name(entry);
            return [library newFunctionWithName:[[NSString alloc] initWithBytes:name.data() length:name.size() encoding:NSASCIIStringEncoding]
                                 constantValues:[MTLFunctionConstantValues new]
                                          error:nil];
        };
        const auto functions = std::apply([&load](auto... entries) { return std::array<id<MTLFunction>, sizeof...(entries)>{load(entries)...}; }, magic_enum::enum_values<Entry>());
        return values::require(std::ranges::none_of(functions, [](id<MTLFunction> function) static { return function == nil; }), values::Rhino_error::missing).transform([&] {
            return std::shared_ptr<Shaders>{new Shaders{device, functions}};
        });
    });
}

auto Shaders::at(Entry entry) const -> id<MTLFunction> { return functions_[std::to_underlying(entry)]; }

auto Shaders::stroke(MTLBlendFactor destination) const -> viewport::Stage {
    return {.vertex = at(Entry::rhino_widget_stroke_vertex), .fragment = at(Entry::rhino_widget_stroke_fragment), .destination = destination};
}

auto Shaders::burst() const -> viewport::Stage {
    return {.vertex = at(Entry::rhino_widget_burst_vertex), .fragment = at(Entry::rhino_widget_burst_fragment), .topology = MTLPrimitiveTopologyClassPoint};
}

auto Shaders::surface(id<MTLFunction> fragment) const -> viewport::Stage { return {.vertex = at(Entry::rhino_widget_surface_vertex), .fragment = fragment}; }

auto Shaders::inset() const -> viewport::Stage { return surface(at(Entry::rhino_widget_inset_fragment)); }

auto Shaders::picture(bool flat, bool sectioned) const -> viewport::Stage {
    return {.vertex = at(flat ? Entry::present_placed_vertex : Entry::present_projected_vertex), .fragment = at(sectioned ? Entry::present_sectioned_fragment : Entry::present_fragment)};
}

// --- [PASSES]

auto draw_shaded(Scene& state, CRhinoDisplayPipeline& pipeline, const std::function<std::expected<void, values::Rhino_error>(Shaders&, const viewport::Pass&)>& draw)
    -> std::expected<void, values::Rhino_error> {
    return viewport::draw_in_pass(pipeline, [&](const viewport::Pass& pass) {
        return shaders_on(state, pass.encoder.device).and_then([&](const std::shared_ptr<Shaders>& shaders) {
            const std::array stages{shaders->stroke(MTLBlendFactorOneMinusSourceAlpha), shaders->burst(), shaders->inset()};
            shaders->pipelines().prepare(pass.format, stages);
            return draw(*shaders, pass);
        });
    });
}

auto draw_surface(id<MTLRenderCommandEncoder> encoder, MTLPrimitiveType type, std::span<const rhino_widget_surface_vertex> vertices) -> std::expected<void, values::Rhino_error> {
    return viewport::bind_bytes(encoder, std::as_bytes(vertices), MTLRenderStageVertex, 0U).transform([&] { [encoder drawPrimitives:type vertexStart:0U vertexCount:vertices.size()]; });
}

// --- [SHADER_VALUES]

auto packed(const ON_3dPoint& point) -> packed_float3 { return {.x = static_cast<float>(point.x), .y = static_cast<float>(point.y), .z = static_cast<float>(point.z)}; }

auto rgba(const ON_Color& color) -> simd_float4 {
    const CColorVec channels{color};
    return simd_float4{channels.x, channels.y, channels.z, 1.0F} * channels.w;
}

auto clipped(const ON_4dPoint& transformed) -> simd_float4 {
    return {static_cast<float>(transformed.x), static_cast<float>(transformed.y), static_cast<float>(0.5 * (transformed.w - transformed.z)), static_cast<float>(transformed.w)};
}

auto clipped(const View& view, const ON_2dPoint& at) -> simd_float2 {
    const ON_4iRect& port = view.port;
    return {
        static_cast<float>(2.0 * (at.x - port.left) / (static_cast<double>(port.right) - port.left) - 1.0),
        static_cast<float>(2.0 * (at.y - port.bottom) / (static_cast<double>(port.top) - port.bottom) - 1.0)
    };
}

}
