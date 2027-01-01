#include "recording.h"

#include <algorithm>
#include <array>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <memory>
#include <ranges>
#include <span>
#include <string>
#include <utility>

#import <Foundation/NSProcessInfo.h>
#import <Metal/Metal.h>
#include <openvdb/io/File.h>
#include <openvdb/openvdb.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/traversal.hxx"
#include "data/parameters/vectors.h"
#include "graphics/scheduling/errors.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/pixel_format.h"
#include "graphics/simulation/world.h"
#include "graphics/simulation/world.hxx"

#include "flow.h"
#include "flow.hxx"

namespace {

using data::outcomes::borrowed;
using data::outcomes::each;
using graphics::scheduling::Cause;
using graphics::scheduling::Copy;
using graphics::scheduling::Failure;
using graphics::scheduling::Queue;
using graphics::scheduling::Range;
using graphics::scheduling::reported;
using graphics::scheduling::Schedule;
using graphics::scheduling::valid;
using graphics::simulation::Fluid;
using graphics::simulation::Fluid_layer;
using graphics::simulation::fluid_layers;

// --- [TYPES] ---------------------------------------------------------------------------

struct Snapshot {
    simulation_recording record{};
    std::array<id<MTLTexture> _Nullable, fluid_layers.size()> textures{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [GRIDS]

auto lanes(packed_float3 value) -> openvdb::Vec3s { return {value.x, value.y, value.z}; }

auto packed(const openvdb::Vec3s& value) -> packed_float3 { return {.x = value.x(), .y = value.y(), .z = value.z()}; }

auto cells(MTLSize size) -> openvdb::Vec3i { return {static_cast<int>(size.width), static_cast<int>(size.height), static_cast<int>(size.depth)}; }

auto coordinates(MTLSize size) {
    return std::views::indices(size.width * size.height * size.depth) | std::views::transform([size](std::size_t index) {
        const auto row = index / size.width;
        return std::pair{index, openvdb::Coord{static_cast<int>(index % size.width), static_cast<int>(row % size.height), static_cast<int>(row / size.height)}};
    });
}

template <typename Grid>
auto written(const Snapshot& snapshot, const Fluid_layer& layer, MTLSize size, const imaging_pixel_layout& layout, const std::string& name, typename Grid::ValueType outside, auto sample)
    -> openvdb::GridBase::Ptr {
    const auto& box = snapshot.record.domain;
    const openvdb::Vec3d spacing = openvdb::Vec3d{lanes(box.size)} / openvdb::Vec3d{cells(size)};
    const auto transform = openvdb::math::Transform::createLinearTransform(1.0);
    transform->preScale({spacing.x(), spacing.y(), spacing.z() > 0.0 ? spacing.z() : 1.0});
    transform->postTranslate(openvdb::Vec3d{lanes(box.origin)} + 0.5 * spacing);
    auto grid = Grid::create(outside);
    grid->setTransform(transform);
    grid->setName(name);
    grid->setSaveFloatAsHalf(layout.component == MTLDataTypeHalf && layer.role != simulation_fluid_role_matter && layer.role != simulation_fluid_role_color);
    grid->insertMeta("cells", openvdb::Vec3IMetadata{cells(size)});
    const bool staggered = layer.role == simulation_fluid_role_velocity || layer.role == simulation_fluid_role_faces || layer.role == simulation_fluid_role_walls;
    grid->setGridClass(staggered && std::same_as<Grid, openvdb::Vec3SGrid> ? openvdb::GRID_STAGGERED : openvdb::GRID_UNKNOWN);
    auto access = grid->getAccessor();
    std::ranges::for_each(coordinates(size), [&](const auto& item) {
        const auto& [index, coordinate] = item;
        const auto value = sample(index * layout.channels);
        std::ranges::for_each(std::views::repeat(value, openvdb::math::isExactlyEqual(value, outside) ? 0 : 1), [&](const auto& active) { access.setValue(coordinate, active); });
    });
    return grid;
}

// --- [TRANSFER]

auto transferred(const Queue& queue, id<MTLTexture> texture, bool reading, auto convert) -> std::expected<void, Failure> {
    const auto size = MTLSizeMake(texture.width, texture.height, texture.depth);
    const auto layout = imaging_pixel_format_layout(texture.pixelFormat, MTLBlitOptionNone);
    const auto row = size.width * layout.block.bytes;
    const auto length = row * size.height * size.depth;
    return graphics::scheduling::buffer(queue.memory(), length, MTLResourceStorageModeShared).and_then([&](id<MTLBuffer> storage) {
        const Range bytes{.buffer = storage, .stride = row, .length = length};
        const auto copy = [&](Schedule& schedule) { return schedule.run(reading ? Copy{.from = bytes, .into = texture} : Copy{.from = texture, .into = bytes}); };
        const auto move = [&] {
            return layout.component == MTLDataTypeFloat ? convert(size, layout, borrowed(static_cast<float*>(storage.contents), length / sizeof(float)))
                                                        : convert(size, layout, borrowed(static_cast<_Float16*>(storage.contents), length / sizeof(_Float16)));
        };
        return reading ? move().and_then([&] { return queue.submit(copy); }) : queue.submit(copy).and_then(move);
    });
}

auto keep(const Queue& queue, const std::string& path, const Snapshot& snapshot) -> std::expected<void, Failure> {
    openvdb::initialize();
    const auto& record = snapshot.record;
    openvdb::MetaMap metadata;
    metadata.insertMeta("seconds", openvdb::DoubleMetadata{record.seconds});
    metadata.insertMeta("origin", openvdb::Vec3SMetadata{lanes(record.domain.origin)});
    metadata.insertMeta("size", openvdb::Vec3SMetadata{lanes(record.domain.size)});
    metadata.insertMeta("ambient", openvdb::FloatMetadata{record.temperature});
    metadata.insertMeta("ambient_density", openvdb::FloatMetadata{record.density});
    metadata.insertMeta("step", openvdb::DoubleMetadata{record.step});
    const auto sides = [](const auto& values) static {
        const auto [x, y, z] = std::to_array(values);
        return openvdb::Vec3IMetadata{openvdb::Vec3i{int(x), int(y), int(z)}};
    };
    metadata.insertMeta("lower", sides(record.domain.lower));
    metadata.insertMeta("upper", sides(record.domain.upper));
    metadata.insertMeta("heat", openvdb::FloatMetadata{record.heat});
    openvdb::GridPtrVec grids;
    return each(fluid_layers | std::views::filter([&](const Fluid_layer& layer) { return snapshot.textures[layer.role] != nil; }), [&](const Fluid_layer& layer) {
        const id<MTLTexture> texture = snapshot.textures[layer.role];
        return valid({{.holds = texture.pixelFormat == static_cast<MTLPixelFormat>(layer.format), .reason = "texture format differs from the recorded fluid field", .control = layer.names.front()}})
            .and_then([&] {
                return transferred(queue, texture, false, [&]<typename Value>(MTLSize size, const imaging_pixel_layout& layout, std::span<Value> data) -> std::expected<void, Failure> {
                    const bool colored = layer.role == simulation_fluid_role_color;
                    std::ranges::for_each(std::views::repeat(layer.names.front(), layer.vector ? 1 : 0), [&](const char* name) {
                        const openvdb::Vec3s outside{colored ? 1.0F : 0.0F};
                        grids.push_back(written<openvdb::Vec3SGrid>(snapshot, layer, size, layout, name, outside, [&](std::size_t at) {
                            const openvdb::Vec3s value{float(data[at]), float(data[at + 1U]), float(data[at + 2U])};
                            return !colored ? value : data[at + 3U] > 0 ? value / float(data[at + 3U]) : outside;
                        }));
                    });
                    std::ranges::for_each(layer.scalars(layout.channels), [&](std::size_t lane) {
                        const float outside = layer.role == simulation_fluid_role_matter && lane == 0U ? record.temperature : 0.0F;
                        grids.push_back(written<openvdb::FloatGrid>(
                            snapshot, layer, size, layout, layer.names[layer.vector ? 1U : lane], outside, [&](std::size_t at) { return outside + float(data[at + lane]); }));
                    });
                    return {};
                });
            });
    }).transform([&] { openvdb::io::File{path}.write(grids, metadata); });
}

template <typename Grid>
auto read_grid(openvdb::io::File& file, const std::string& name, auto read) -> std::expected<void, Failure> {
    const auto grid = openvdb::gridPtrCast<Grid>(file.readGrid(name));
    return valid({{.holds = grid != nullptr, .cause = Cause::failed, .reason = "recorded grid has the wrong type", .control = name}}).transform([&] { read(grid->getConstAccessor()); });
}

auto loaded(const Queue& queue, openvdb::io::File& file) -> std::expected<Snapshot, Failure> {
    const auto metadata = file.getMetadata();
    const auto lower = metadata->metaValue<openvdb::Vec3i>("lower");
    const auto upper = metadata->metaValue<openvdb::Vec3i>("upper");
    Snapshot snapshot{
        .record = {
            .domain =
                {.origin = packed(metadata->metaValue<openvdb::Vec3s>("origin")),
                    .size = packed(metadata->metaValue<openvdb::Vec3s>("size")),
                    .lower = {simulation_side(lower.x()), simulation_side(lower.y()), simulation_side(lower.z())},
                    .upper = {simulation_side(upper.x()), simulation_side(upper.y()), simulation_side(upper.z())}},
            .seconds = metadata->metaValue<double>("seconds"),
            .temperature = metadata->metaValue<float>("ambient"),
            .density = metadata->metaValue<float>("ambient_density"),
            .step = metadata->metaValue<double>("step"),
            .heat = metadata->metaValue<float>("heat")
        }
    };
    return each(fluid_layers | std::views::filter([&](const Fluid_layer& layer) { return file.hasGrid(layer.names.front()); }), [&](const Fluid_layer& layer) {
        const auto extent = file.readGridMetadata(layer.names.front())->metaValue<openvdb::Vec3i>("cells");
        const auto size = MTLSizeMake(static_cast<NSUInteger>(extent.x()), static_cast<NSUInteger>(extent.y()), static_cast<NSUInteger>(extent.z()));
        const auto type = layer.role == simulation_fluid_role_picture ? MTLTextureType2D : MTLTextureType3D;
        return graphics::scheduling::texture(queue.memory(), {.format = static_cast<MTLPixelFormat>(layer.format), .extent = size, .type = type}).and_then([&](id<MTLTexture> texture) {
            snapshot.textures[layer.role] = texture;
            return transferred(queue, texture, true, [&]<typename Value>(MTLSize shape, const imaging_pixel_layout& layout, std::span<Value> data) -> std::expected<void, Failure> {
                const auto scalar = [&](std::size_t lane) {
                    const float outside = layer.role == simulation_fluid_role_matter && lane == 0U ? snapshot.record.temperature : 0.0F;
                    return read_grid<openvdb::FloatGrid>(file, layer.names[layer.vector ? 1U : lane], [&](const auto& access) {
                        std::ranges::for_each(coordinates(shape), [&](const auto& item) {
                            const auto& [index, coordinate] = item;
                            data[index * layout.channels + lane] = static_cast<Value>(access.getValue(coordinate) - outside);
                        });
                    });
                };
                const auto vector = [&](const auto& access) {
                    std::ranges::for_each(coordinates(shape), [&](const auto& item) {
                        const auto& [index, coordinate] = item;
                        const auto at = index * layout.channels;
                        const auto value = access.getValue(coordinate) * (layer.role == simulation_fluid_role_color ? float(data[at + 3U]) : 1.0F);
                        data[at] = static_cast<Value>(value.x());
                        data[at + 1U] = static_cast<Value>(value.y());
                        data[at + 2U] = static_cast<Value>(value.z());
                    });
                };
                return each(layer.scalars(layout.channels), scalar).and_then([&] {
                    return layer.vector ? read_grid<openvdb::Vec3SGrid>(file, layer.names.front(), vector) : std::expected<void, Failure>{};
                });
            });
        });
    }).transform([&] { return std::move(snapshot); });
}

auto opened(const Queue& queue, const std::string& path) -> std::expected<Snapshot, Failure> {
    openvdb::initialize();
    openvdb::io::File file{path};
    file.open();
    const auto& velocity = fluid_layers[simulation_fluid_role_velocity];
    const auto& matter = fluid_layers[simulation_fluid_role_matter];
    return valid({{.holds = file.hasGrid(velocity.names.front()) && file.hasGrid(matter.names[2]), .cause = Cause::failed, .reason = "the file lacks the grids of a recorded flow"}}).and_then([&] {
        return loaded(queue, file);
    });
}

}

// --- [INTERFACE]

auto simulation_fluid_keep(const simulation_fluid* fluid, const simulation_frame* frame, const char* path, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& flow = fluid->held;
        return flow.state(*frame).and_then([&](const Fluid::State& state) {
            Snapshot snapshot{.record = state.record};
            snapshot.record.seconds = frame->held->seconds;
            std::ranges::for_each(fluid_layers, [&](const Fluid_layer& layer) { snapshot.textures[layer.role] = state.made.at(layer.role); });
            return keep(flow.world->queue(), path, snapshot);
        });
    });
}

auto simulation_fluid_open(const simulation_fluid* fluid, const char* path, simulation_frame** frame, void** error) noexcept -> scheduling_status {
    return reported(error, [&] {
        const auto& flow = fluid->held;
        return opened(flow.world->queue(), path).and_then([&](const Snapshot& snapshot) {
            const auto& record = snapshot.record;
            const auto& box = flow.track->solver().domain();
            return valid(
                {{.holds = lanes(box.origin) == lanes(record.domain.origin) && lanes(box.size) == lanes(record.domain.size), .reason = "recording belongs to a different box", .control = "domain"}})
                .transform([&] {
                    Fluid::State state{.record = record};
                    state.record.domain = box;
                    state.made.made.resize(fluid_layers.size());
                    std::ranges::for_each(fluid_layers, [&](const Fluid_layer& layer) { state.made.made[layer.role].resource = snapshot.textures[layer.role]; });
                    *frame = flow.snapshot(record.seconds, std::move(state)).release();
                });
        });
    });
}

auto simulation_recording_transfer(METAL_OBJECT(MTL4CommandQueue) queue, const char* path, simulation_recording* record, void** textures, uint32_t reading, void** error) noexcept
    -> scheduling_status {
    return reported(error, [&] {
        return Queue::open(queue, {.validation = graphics::scheduling::shader_validation(NSProcessInfo.processInfo)}).and_then([&](const std::shared_ptr<Queue>& device) {
            auto slots = borrowed(textures, fluid_layers.size());
            const auto read = [&] {
                return opened(*device, path).transform([&](const Snapshot& snapshot) {
                    *record = snapshot.record;
                    std::ranges::for_each(fluid_layers, [&](const Fluid_layer& layer) { slots[layer.role] = (__bridge_retained void*)snapshot.textures[layer.role]; });
                });
            };
            const auto write = [&] {
                Snapshot snapshot{.record = *record};
                std::ranges::for_each(fluid_layers, [&](const Fluid_layer& layer) { snapshot.textures[layer.role] = (__bridge id<MTLTexture>)slots[layer.role]; });
                return keep(*device, path, snapshot);
            };
            return reading != 0U ? read() : write();
        });
    });
}
