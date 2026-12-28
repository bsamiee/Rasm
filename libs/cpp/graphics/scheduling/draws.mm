#include <functional>
#include <map>
#include <set>
#include <vector>

#include "encoding.hpp"
#include "plan.hpp"
#include "transients.hpp"

#pragma clang assume_nonnull begin

namespace graphics::scheduling {

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto record_alignment = 16UZ;
constexpr auto most_colors = 8UZ;

template <auto Stated, auto Native>
constexpr bool same_number = std::to_underlying(Stated) == std::to_underlying(Native);

static_assert(same_number<scheduling_primitive_point, MTLPrimitiveTypePoint> && same_number<scheduling_primitive_line, MTLPrimitiveTypeLine>);
static_assert(same_number<scheduling_primitive_line_strip, MTLPrimitiveTypeLineStrip> && same_number<scheduling_primitive_triangle, MTLPrimitiveTypeTriangle>);
static_assert(same_number<scheduling_primitive_triangle_strip, MTLPrimitiveTypeTriangleStrip>);

// --- [TYPES] ---------------------------------------------------------------------------

struct Packed {
    std::vector<std::byte> bytes{};
    std::map<const std::vector<std::byte>*, std::size_t> places{};
};

struct Priced {
    const Pipeline& pipeline;
    std::uint64_t workload;
};

struct Groups {
    MTLSize object;
    MTLSize mesh;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [READING]

auto raster_of(const Draw& draw) -> const Raster& { return *draw.kernel.raster; }

auto is_mesh(const Draw& draw) -> bool { return raster_of(draw).primitive == scheduling_primitive_mesh; }

auto primitive_of(const Draw& draw) -> MTLPrimitiveType { return static_cast<MTLPrimitiveType>(raster_of(draw).primitive); }

auto nonempty(const Draw& draw) -> bool { return draw.counted || simd_all(grid_dimensions(draw.grid) > 0U); }

auto stage_of(const Draw& draw, std::size_t index) -> MTLRenderStages {
    switch (static_cast<scheduling_stage>(index)) {
    case scheduling_stage_main:
        return MTLRenderStageFragment;
    case scheduling_stage_vertex:
        return is_mesh(draw) ? MTLRenderStageMesh : MTLRenderStageVertex;
    case scheduling_stage_object:
        return MTLRenderStageObject;
    }
    __builtin_verbose_trap("graphics::scheduling", "a draw binds a stage outside its enumeration");
}

auto groups_of(const Draw& draw, id<MTLRenderPipelineState> state) -> Groups {
    const auto row = [](std::size_t threads) static { return MTLSizeMake(std::max(threads, 1UZ), 1U, 1U); };
    const bool parted = !raster_of(draw).object.empty();
    const auto objects = row(parted ? state.maxTotalThreadsPerObjectThreadgroup : 1U);
    const auto meshes = row(state.maxTotalThreadsPerMeshThreadgroup);
    return {.object = parted ? draw.group.value_or(objects) : objects, .mesh = parted ? meshes : draw.group.value_or(meshes)};
}

auto bound_by(const Drawing& drawing) -> std::vector<Access> {
    constexpr auto read = [](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = false}; };
    constexpr auto written = [](id<MTLAllocation> resource) static { return Access{.resource = resource, .written = true}; };
    std::vector<Access> touched{};
    std::ranges::for_each(drawing.draws, [&](const Draw& draw) {
        touched.append_range(draw.reached | std::views::transform(read));
        touched.append_range(draw.written | std::views::transform(written));
        std::ranges::for_each(draw.counted, [&](const Range& counted) { touched.push_back(read(counted.buffer)); });
        std::ranges::for_each(draw.stages, [&](const Stage_arguments& stage) {
            std::ranges::for_each(stage.textures | std::views::transform([](id<MTLTexture> _Nullable texture) static { return filled(texture); }) | std::views::join,
                [&](id<MTLTexture> texture) { touched.push_back(read(texture)); });
            std::ranges::for_each(stage.arguments, [&](const Argument& argument) {
                argument.value.visit(data::outcomes::Overloaded{
                    [&](const Range& range) { touched.push_back(read(range.buffer)); },
                    [](const std::vector<std::byte>&) static {},
                    [&](id<MTLAccelerationStructure> structure) { touched.push_back(read(structure)); }
                });
            });
        });
    });
    return touched;
}

// --- [COSTS]

auto priced(const Pipelines& pipelines, const Drawing& drawing) -> std::optional<Priced> {
    const auto found = drawing.draws | std::views::transform([&](const Draw& draw) { return pipelines.known(draw.kernel); }) | std::ranges::to<std::vector>();
    const auto mixed = [&] {
        const auto states = found | std::views::transform([](const std::optional<const Pipeline&>& pipeline) static {
            return std::uint64_t{std::bit_cast<std::uintptr_t>((__bridge const void*)pipeline->raster().pipeline)};
        }) | std::ranges::to<std::set>();
        return Priced{.pipeline = *found.front(), .workload = std::ranges::fold_left(states, Digest{}, [](Digest held, std::uint64_t state) static { return held.add(state); }).value()};
    };
    return std::ranges::all_of(found, [](const std::optional<const Pipeline&>& pipeline) static { return pipeline.has_value(); }) ? std::optional{mixed()} : std::nullopt;
}

// --- [RECORDS]

auto packed(const Drawing& drawing) -> Packed {
    Packed held{};
    const auto keep = [&](const std::vector<std::byte>& record) {
        const auto start = aligned(held.bytes.size(), record_alignment);
        held.bytes.resize(start);
        held.bytes.append_range(record);
        held.places.emplace(&record, start);
    };
    std::ranges::for_each(drawing.draws, [&](const Draw& draw) {
        std::ranges::for_each(draw.stages | std::views::transform(&Stage_arguments::arguments) | std::views::join,
            [&](const Argument& argument) { std::ranges::for_each(data::outcomes::borrowed(std::get_if<std::vector<std::byte>>(&argument.value)), keep); });
    });
    held.bytes.resize(std::max(held.bytes.size(), record_alignment));
    return held;
}

// --- [ATTACHMENTS]

auto attach(MTLRenderPassAttachmentDescriptor* into, const Target& target) -> void {
    const bool solid = target.texture.textureType == MTLTextureType3D;
    into.texture = target.texture;
    into.level = target.level;
    into.slice = solid ? 0U : target.plane;
    into.depthPlane = solid ? target.plane : 0U;
    into.loadAction = target.cleared ? MTLLoadActionClear : MTLLoadActionLoad;
    into.storeAction = MTLStoreActionStore;
}

template <typename Descriptor>
auto attached(Descriptor* pass, const Drawing& drawing) -> Descriptor* {
    std::ranges::for_each(std::views::enumerate(drawing.colors), [&](const auto& row) {
        const auto& [index, target] = row;
        MTLRenderPassColorAttachmentDescriptor* const color = pass.colorAttachments[static_cast<NSUInteger>(index)];
        const auto clear = simd_double(target.clear);
        attach(color, target);
        color.clearColor = MTLClearColorMake(clear.x, clear.y, clear.z, clear.w);
    });
    std::ranges::for_each(drawing.depth, [&](const Target& depth) {
        attach(pass.depthAttachment, depth);
        pass.depthAttachment.clearDepth = static_cast<double>(depth.clear.x);
    });
    return pass;
}

// --- [METAL_4]

struct Latest {
    id<MTL4RenderCommandEncoder> encoder;
    std::span<const id<MTL4ArgumentTable>> tables;
    MTLGPUAddress records;

    auto image(const Draw&, std::size_t stage, std::size_t slot, id<MTLTexture> _Nullable held) const -> void {
        [tables[stage] setTexture:(held != nil ? held.gpuResourceID : MTLResourceID{}) atIndex:slot];
    }

    auto memory(const Draw&, std::size_t stage, std::size_t slot, id<MTLBuffer> _Nullable held, std::size_t offset) const -> void { [tables[stage] setAddress:held.gpuAddress + offset atIndex:slot]; }

    auto record(const Draw&, std::size_t stage, std::size_t slot, std::size_t offset) const -> void { [tables[stage] setAddress:records + offset atIndex:slot]; }

    auto structure(const Draw&, std::size_t stage, std::size_t slot, id<MTLAccelerationStructure> held) const -> void { [tables[stage] setResource:held.gpuResourceID atBufferIndex:slot]; }

    auto open(const Draw& draw) const -> void {
        std::ranges::for_each(std::views::indices(tables.size()), [&](std::size_t stage) { [encoder setArgumentTable:tables[stage] atStages:stage_of(draw, stage)]; });
    }

    auto launch(const Draw& draw, const Groups& groups, const Range& counted) const -> void {
        const auto address = counted.buffer.gpuAddress + counted.offset;
        is_mesh(draw) ? [encoder drawMeshThreadgroupsWithIndirectBuffer:address threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
                      : [encoder drawPrimitives:primitive_of(draw) indirectBuffer:address];
    }
};

// --- [METAL_3]

struct Earlier {
    id<MTLRenderCommandEncoder> encoder;
    id<MTLBuffer> records;

    auto image(const Draw& draw, std::size_t stage, std::size_t slot, id<MTLTexture> _Nullable held) const -> void {
        switch (static_cast<scheduling_stage>(stage)) {
        case scheduling_stage_main:
            return [encoder setFragmentTexture:held atIndex:slot];
        case scheduling_stage_vertex:
            return is_mesh(draw) ? [encoder setMeshTexture:held atIndex:slot] : [encoder setVertexTexture:held atIndex:slot];
        case scheduling_stage_object:
            return [encoder setObjectTexture:held atIndex:slot];
        }
    }

    auto memory(const Draw& draw, std::size_t stage, std::size_t slot, id<MTLBuffer> _Nullable held, std::size_t offset) const -> void {
        switch (static_cast<scheduling_stage>(stage)) {
        case scheduling_stage_main:
            return [encoder setFragmentBuffer:held offset:offset atIndex:slot];
        case scheduling_stage_vertex:
            return is_mesh(draw) ? [encoder setMeshBuffer:held offset:offset atIndex:slot] : [encoder setVertexBuffer:held offset:offset atIndex:slot];
        case scheduling_stage_object:
            return [encoder setObjectBuffer:held offset:offset atIndex:slot];
        }
    }

    auto record(const Draw& draw, std::size_t stage, std::size_t slot, std::size_t offset) const -> void { memory(draw, stage, slot, records, offset); }

    auto structure(const Draw&, std::size_t stage, std::size_t slot, id<MTLAccelerationStructure> held) const -> void {
        stage == scheduling_stage_vertex ? [encoder setVertexAccelerationStructure:held atBufferIndex:slot] : [encoder setFragmentAccelerationStructure:held atBufferIndex:slot];
    }

    auto open(const Draw& draw) const -> void {
        const auto stages = is_mesh(draw) ? MTLRenderStageObject | MTLRenderStageMesh | MTLRenderStageFragment : MTLRenderStageVertex | MTLRenderStageFragment;
        const auto use = [&](id<MTLAllocation> held, MTLResourceUsage usage) {
            [held conformsToProtocol:@protocol(MTLHeap)] ? [encoder useHeap:static_cast<id<MTLHeap>>(held) stages:stages]
                                                         : [encoder useResource:static_cast<id<MTLResource>>(held) usage:usage stages:stages];
        };
        std::ranges::for_each(draw.reached, [&](id<MTLAllocation> held) { use(held, MTLResourceUsageRead); });
        std::ranges::for_each(draw.written, [&](id<MTLAllocation> held) { use(held, MTLResourceUsageRead | MTLResourceUsageWrite); });
    }

    auto launch(const Draw& draw, const Groups& groups, const Range& counted) const -> void {
        is_mesh(draw)
            ? [encoder drawMeshThreadgroupsWithIndirectBuffer:counted.buffer indirectBufferOffset:counted.offset threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
            : [encoder drawPrimitives:primitive_of(draw) indirectBuffer:counted.buffer indirectBufferOffset:counted.offset];
    }
};

// --- [ENCODING]

auto encode(const auto& into, const Pipelines& pipelines, const Drawing& drawing, const Packed& records, simd_ulong3 part) -> void {
    const auto encoder = into.encoder;
    const simd_ulong3 first = (extent_of(drawing) - part) / 2U;
    const auto launch = [&](const Draw& draw, const Groups& groups) {
        is_mesh(draw) ? [encoder drawMeshThreadgroups:draw.grid threadsPerObjectThreadgroup:groups.object threadsPerMeshThreadgroup:groups.mesh]
                      : [encoder drawPrimitives:primitive_of(draw) vertexStart:draw.origin.width vertexCount:draw.grid.width instanceCount:draw.grid.height baseInstance:draw.origin.height];
    };
    const auto bind = [&](const Draw& draw, std::size_t stage) {
        const auto& [textures, arguments] = draw.stages[stage];
        std::ranges::for_each(std::views::indices(textures.size()), [&](std::size_t slot) { into.image(draw, stage, slot, textures[slot]); });
        std::ranges::for_each(arguments, [&](const Argument& argument) {
            argument.value.visit(data::outcomes::Overloaded{
                [&](const Range& range) { into.memory(draw, stage, argument.slot, range.buffer, range.offset); },
                [&](const std::vector<std::byte>& record) { into.record(draw, stage, argument.slot, records.places.at(&record)); },
                [&](id<MTLAccelerationStructure> structure) { into.structure(draw, stage, argument.slot, structure); }
            });
        });
    };
    const auto release = [&](const Draw& draw, std::size_t stage) {
        const auto& [textures, arguments] = draw.stages[stage];
        std::ranges::for_each(std::views::indices(textures.size()), [&](std::size_t slot) { into.image(draw, stage, slot, nil); });
        std::ranges::for_each(arguments, [&](const Argument& argument) { into.memory(draw, stage, argument.slot, nil, 0U); });
    };
    [encoder setScissorRect:MTLScissorRect{.x = first.x, .y = first.y, .width = part.x, .height = part.y}];
    std::ranges::for_each(drawing.draws | std::views::filter([](const Draw& draw) static { return nonempty(draw); }), [&](const Draw& draw) {
        const auto& [pipeline, depth] = pipelines.known(draw.kernel)->raster();
        const auto groups = groups_of(draw, pipeline);
        const auto stages = std::views::indices(draw.stages.size());
        [encoder setRenderPipelineState:pipeline];
        [encoder setDepthStencilState:depth];
        into.open(draw);
        std::ranges::for_each(stages, std::bind_front(bind, std::cref(draw)));
        std::ranges::for_each(draw.memory, [&](const Group_memory& memory) { [encoder setObjectThreadgroupMemoryLength:aligned(memory.bytes, record_alignment) atIndex:memory.slot]; });
        draw.counted ? into.launch(draw, groups, *draw.counted) : launch(draw, groups);
        std::ranges::for_each(stages, std::bind_front(release, std::cref(draw)));
    });
}

auto used_by(const Pipelines& pipelines, const Drawing& drawing) -> std::vector<Pipeline> {
    return drawing.draws | std::views::transform([&](const Draw& draw) { return *pipelines.known(draw.kernel); }) | std::ranges::to<std::vector>();
}

}

// --- [READING] -------------------------------------------------------------------------

auto valid_drawing(const Drawing& drawing) -> std::expected<void, Failure> {
    const auto agrees = [&](const Draw& draw) { return draw.kernel.raster && draw.kernel.raster->targets.size() == drawing.colors.size(); };
    const auto slotted = [](const Stage_arguments& stage) static {
        return stage.textures.size() <= texture_slots && std::ranges::all_of(stage.arguments, [](const Argument& argument) static { return argument.slot < buffer_slots; });
    };
    return valid(
        {{.holds = !drawing.draws.empty() && (!drawing.colors.empty() || drawing.depth), .reason = "a render pass needs a draw and a target"},
            {.holds = drawing.colors.size() <= most_colors, .reason = "a render pass has more color targets than the device offers"},
            {.holds = std::ranges::all_of(drawing.draws, agrees), .reason = "a draw is compiled for other targets than its render pass has"},
            {.holds = std::ranges::all_of(drawing.draws, [&](const Draw& draw) { return std::ranges::all_of(draw.stages, slotted); }), .reason = "exceeds the argument slots available to a draw"}});
}

auto extent_of(const Drawing& drawing) -> simd_ulong3 {
    const auto& target = drawing.colors.empty() ? *drawing.depth : drawing.colors.front();
    return {std::max(target.texture.width >> target.level, 1UZ), std::max(target.texture.height >> target.level, 1UZ), 1U};
}

auto accesses_of(const Drawing& drawing) -> std::vector<Access> {
    constexpr auto written = [](const Target& target) static { return Access{.resource = target.texture, .written = true}; };
    auto touched = bound_by(drawing);
    touched.append_range(std::views::concat(drawing.colors | std::views::transform(written), drawing.depth | std::views::transform(written)));
    return touched;
}

auto Drawing::continues(const Drawing& later) const -> bool {
    constexpr auto same = [](const Target& held, const Target& next) static { return held.texture == next.texture && held.level == next.level && held.plane == next.plane && !next.cleared; };
    const auto before = accesses_of(*this);
    const auto meets = [&](const Access& next) { return std::ranges::any_of(before, [&](const Access& held) { return (held.written || next.written) && aliases(held.resource, next.resource); }); };
    return std::ranges::equal(colors, later.colors, same) && std::ranges::equal(depth, later.depth, same) && std::ranges::none_of(bound_by(later), meets);
}

// --- [COSTS] ---------------------------------------------------------------------------

auto work_of(const Drawing& drawing, simd_ulong3 part) -> double {
    const auto pixels = static_cast<double>(part.x) * static_cast<double>(part.y);
    const auto works = drawing.draws | std::views::transform([pixels](const Draw& draw) {
        const auto& [across, down, deep] = draw.grid;
        return (draw.weight > 0.0 ? draw.weight : 1.0) * (pixels + static_cast<double>(across) * static_cast<double>(down) * static_cast<double>(deep));
    });
    return std::ranges::fold_left(works, 0.0, std::plus{});
}

auto timing_of(const Pipelines& pipelines, const Drawing& drawing) -> std::shared_ptr<Timing> {
    const auto [pipeline, workload] = *priced(pipelines, drawing);
    return pipeline.timing(workload);
}

auto cost_of(const Pipelines& pipelines, const Drawing& drawing) -> scheduling_cost {
    return priced(pipelines, drawing).transform([](const Priced& held) static { return held.pipeline.cost(held.workload); }).value_or(scheduling_cost{});
}

// --- [RENDER_PASSES] -------------------------------------------------------------------

auto render_pass(const Drawing& drawing) -> MTLRenderPassDescriptor* { return attached([MTLRenderPassDescriptor renderPassDescriptor], drawing); }

auto Command_slot::draw(const Pipelines& pipelines, const Drawing& drawing, std::span<const Storage> accesses, simd_ulong3 part) -> std::expected<void, Failure> {
    const auto records = packed(drawing);
    return store(records.bytes).and_then([&](MTLGPUAddress start) {
        auto used = used_by(pipelines, drawing);
        std::ranges::for_each(used, [&](const Pipeline& pipeline) { retain(pipeline.raster().pipeline); });
        drawn.append_range(std::move(used));
        return leave(accesses, nil, [&] {
            const id<MTL4RenderCommandEncoder> open = [commands renderCommandEncoderWithDescriptor:attached([MTL4RenderPassDescriptor new], drawing)];
            encode(Latest{.encoder = open, .tables = stages, .records = start}, pipelines, drawing, records, part);
            [open endEncoding];
        });
    });
}

auto record(const Pipelines& pipelines, const Drawing& drawing, id<MTLRenderCommandEncoder> encoder, id<MTLFence> _Nullable fence, NSMutableSet<id<MTLAllocation>>* retained)
    -> std::expected<std::vector<Pipeline>, Failure> {
    const auto records = packed(drawing);
    const auto structured = [](const Draw& draw) static {
        const auto takes = [](const Stage_arguments& stage) static {
            return std::ranges::any_of(stage.arguments, [](const Argument& argument) static { return std::holds_alternative<id<MTLAccelerationStructure>>(argument.value); });
        };
        return !is_mesh(draw) || std::ranges::none_of(draw.stages | std::views::drop(std::size_t{scheduling_stage_vertex}), takes);
    };
    return valid({{.holds = std::ranges::all_of(drawing.draws, structured), .reason = "a Metal 3 mesh or object function takes no acceleration structure", .cause = Cause::unsupported}})
        .and_then([&] { return buffer(encoder.device, records.bytes); })
        .transform([&](id<MTLBuffer> held) {
            const auto fences = filled(fence);
            const auto starts = std::ranges::fold_left(drawing.draws, MTLRenderStages{}, [](MTLRenderStages stages, const Draw& draw) static {
                return stages | (is_mesh(draw) ? MTLRenderStageObject | MTLRenderStageMesh : MTLRenderStageVertex);
            });
            auto used = used_by(pipelines, drawing);
            [retained addObject:held];
            std::ranges::for_each(accesses_of(drawing), [&](const Access& access) { [retained addObject:access.resource]; });
            std::ranges::for_each(fences, [&](id<MTLFence> open) { [encoder waitForFence:open beforeStages:starts]; });
            encode(Earlier{.encoder = encoder, .records = held}, pipelines, drawing, records, extent_of(drawing));
            std::ranges::for_each(fences, [&](id<MTLFence> open) { [encoder updateFence:open afterStages:MTLRenderStageFragment]; });
            return used;
        });
}

}

#pragma clang assume_nonnull end
