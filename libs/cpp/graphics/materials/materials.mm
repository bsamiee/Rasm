#include "graphics/materials/materials.h"

#include <simd/geometry.h>

#include <bit>
#include <cmath>

#include "graphics/imaging/relief/conversion.h"
#include "graphics/imaging/relief/exposure.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/grid.h"

using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::scalar_size;
using graphics::materials::viewed;
using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Cost;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Kernel;
using graphics::scheduling::Outcome;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::texture;

// --- [TYPES] ---------------------------------------------------------------------------

struct material_program {
    struct Node {
        std::string stage;
        std::vector<std::byte> record;
        std::vector<material_varying> varying;
        std::uint32_t before;
        std::uint32_t second;
    };

    material_library& library;
    std::vector<Node> nodes;
    std::size_t formed;
    std::vector<material_node> described{nodes | std::views::transform([](const Node& node) static {
        return material_node{.stage = node.stage.c_str(), .record = node.record.data(), .size = node.record.size(), .varying = node.varying.data(), .varying_count = node.varying.size(), .before = node.before, .second = node.second};
    }) | std::ranges::to<std::vector>()};
    material_graph graph{.nodes = described.data(), .count = described.size(), .formed = formed};
    std::vector<std::size_t> slots{std::ranges::fold_left(std::views::indices(nodes.size()), std::vector<std::size_t>{0U}, [this](std::vector<std::size_t> held, std::size_t index) {
        const auto busy = [&](std::size_t slot) { return std::ranges::any_of(std::views::indices(held.size()), [&](std::size_t surface) { return held[surface] == slot && reads(surface, index); }); };
        held.push_back(*std::ranges::find_if_not(std::views::iota(0UZ), busy));
        return held;
    })};

    auto reads(std::size_t surface, std::size_t first) const -> bool {
        return std::ranges::any_of(nodes | std::views::drop(first), [surface](const Node& node) { return node.before == surface || (surface > 0U && node.second == surface); });
    }

    auto fields(auto... kinds) const -> std::vector<material_field> {
        return nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform(&material_varying::field)
               | std::views::filter([=](const material_field& field) { return (... || (field.kind == kinds)); }) | std::ranges::to<std::vector>();
    }
};

namespace {

struct Tile {
    metal_grid_origin first;
    std::uint32_t width;
    std::uint32_t height;
};

struct Surroundings {
    id<MTLTexture> _Nullable sky;
    id<MTLTexture> _Nullable curvature;
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
    id<MTLTexture> _Nullable regions;
    id<MTLTexture> _Nullable heights;
};

struct Work {
    material_library& library;
    std::function<Outcome<>(const Pass&)> send;
    Outcome<> fate{};

    auto add(const Pass& pass) -> void { fate = fate ? send(pass) : fate; }

    template <typename Made>
    auto kept(const Outcome<Made>& made) -> Made _Nullable {
        fate = fate && !made ? Outcome<>{std::unexpected{made.error()}} : fate;
        return made.value_or(nil);
    }

    auto image(const Shape& shape) -> id<MTLTexture> { return kept(texture(library.device(), shape)); }

    auto memory(std::size_t length) -> id<MTLBuffer> { return kept(buffer(library.device(), length)); }

    auto uploaded(std::span<const std::byte> held) -> id<MTLBuffer> { return kept(buffer(library.device(), held)); }
};

struct Cut {
    id<MTLBuffer> _Nullable path{};
    metal_grid_origin extent{};
};

struct Derived {
    material_field_kind kind;
    float radius;
    id<MTLTexture> texture;
};

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto largest_tile = 256U;
constexpr auto state_share = 1.0 / 16.0;
constexpr auto coarsest_side = 64U;
constexpr auto free_columns = 3U;
constexpr auto lane_count = std::uint32_t{sizeof(simd_float4) / sizeof(float)};

auto level_of(id<MTLTexture> texture, std::size_t level) -> id<MTLTexture> {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)];
}

constexpr auto rows_of(auto... properties) -> std::uint32_t { return (... | (1U << (properties / lane_count))); }

constexpr std::array derived_rows{
    std::pair{material_property_color, rows_of(material_property_base, material_property_conductor, material_property_opacity)},
    std::pair{material_property_normal, rows_of(material_property_slope)},
    std::pair{material_property_coat_normal, rows_of(material_property_coat_slope)},
    std::pair{material_property_resolved_roughness, rows_of(material_property_roughness, material_property_slope_variance)},
    std::pair{material_property_coat_resolved_roughness, rows_of(material_property_coat_roughness, material_property_coat_slope_variance)},
    std::pair{material_property_direction, rows_of(material_property_anisotropy)}
};

constexpr std::array counted_formats{MTLPixelFormatR8Uint, MTLPixelFormatR16Uint, MTLPixelFormatR32Uint};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto property_rows(material_property property) -> std::uint32_t {
    const auto* const found = std::ranges::find(derived_rows, property, &std::pair<material_property, std::uint32_t>::first);
    return found != derived_rows.end() ? found->second : rows_of(property);
}

auto tiles_over(std::uint32_t side, std::uint32_t width, std::uint32_t height) -> std::vector<Tile> {
    const auto columns = (width + side - 1U) / side;
    return std::views::indices(columns * ((height + side - 1U) / side)) | std::views::transform([=](std::uint32_t index) {
               const metal_grid_origin first{.x = index % columns * side, .y = index / columns * side};
               return Tile{.first = first, .width = std::min(side, width - first.x), .height = std::min(side, height - first.y)};
           })
           | std::ranges::to<std::vector>();
}

// --- [BAKING] --------------------------------------------------------------------------

struct Baking {
    Work& work;
    const material_program& program;
    const material_bake& bake;
    float footprint{};
    Relief_domain domain{.texel_size = bake.domain.placement.texel, .across = bake.domain.across, .down = bake.domain.down};
    std::size_t state_size{work.library.binding("material_placed", 4U).bufferDataSize};
    std::size_t share_size{work.library.binding("material_varied", 6U).bufferDataSize};
    std::size_t record_size{std::ranges::fold_left(program.nodes, 0UZ, [](std::size_t held, const material_program::Node& node) static { return node.varying.empty() ? held : std::max(held, node.record.size()); })};
    std::uint32_t side{std::min(largest_tile, std::bit_floor(static_cast<std::uint32_t>(std::sqrt(
        state_share * static_cast<double>(work.library.device().recommendedMaxWorkingSetSize) / static_cast<double>((bake.domain.overlap > 0.0F ? 4U : 1U) * (std::ranges::max(program.slots) + 1U) * state_size + record_size + share_size)))))};
    std::size_t tile_texels{std::size_t{side} * side};
    std::vector<id<MTLBuffer>> records{program.nodes | std::views::transform([this](const material_program::Node& node) { return work.uploaded(node.record); }) | std::ranges::to<std::vector>()};
    std::vector<Derived> derived{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch{};
    std::array<Cut, 2U> cuts{};
    float feather{std::max(1.0F, std::min(bake.domain.feather / bake.domain.placement.texel, 0.5F * (static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bake.domain.width / 2U, bake.domain.height / 2U})) - float{free_columns})))};

    // --- [PASSES]

    auto region(const Tile& tile, metal_grid_origin continued = {}) const -> Material_region {
        auto placement = bake.domain.placement;
        const auto& turn = placement.turn;
        placement.turn = simd_length_squared(simd_float4{turn.x, turn.y, turn.z, turn.w}) > 0.0F ? turn : metal_packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F};
        return {
            .placement = placement,
            .domain = domain,
            .extent = {.x = bake.domain.width, .y = bake.domain.height},
            .first = tile.first,
            .continued = continued,
            .stride = side,
            .feather = feather,
            .footprint = footprint,
        };
    }

    auto pass(std::string kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, std::initializer_list<std::pair<std::size_t, id<MTLBuffer> _Nullable>> buffers, const Material_region& constants) const -> Pass {
        std::vector<Argument> arguments{{.slot = 2U, .value = bytes(constants)}};
        std::ranges::for_each(buffers, [&](const auto& bound) { bound.second != nil ? arguments.push_back({.slot = bound.first, .value = Range{.buffer = bound.second}}) : void(); });
        return {
            .kernel = {.name = std::move(kernel)},
            .grid = MTLSizeMake(tile.width, tile.height, 1U),
            .origin = MTLSizeMake(tile.first.x, tile.first.y, 0U),
            .textures = std::move(textures),
            .arguments = std::move(arguments),
        };
    }

    auto relieved(std::string kernel, std::vector<id<MTLTexture> _Nullable> textures, const auto& settings) -> id<MTLTexture> {
        const id<MTLTexture> output = textures.front();
        work.add({.kernel = {.name = std::move(kernel)}, .grid = MTLSizeMake(output.width, output.height, 1U), .textures = std::move(textures), .arguments = {{.slot = 0U, .value = bytes(settings)}}});
        return output;
    }

    auto kept(const std::string& name, std::size_t size) -> id<MTLBuffer> {
        const auto found = scratch.find(name);
        return found != scratch.end() ? found->second : scratch.emplace(name, work.memory(size)).first->second;
    }

    auto image(MTLPixelFormat format, std::size_t width, std::size_t height) -> id<MTLTexture> { return work.image({.format = format, .extent = MTLSizeMake(width, height, 1U)}); }

    // --- [STAGES]

    auto derived_of(const material_field& field) const {
        return std::ranges::find_if(derived, [&](const Derived& held) { return held.kind == field.kind && std::is_eq(held.radius <=> field.radius); });
    }

    auto resolved(material_varying control, std::vector<id<MTLAllocation>>& reached) const -> material_varying {
        auto& field = control.field;
        const bool sheltered = field.kind == material_field_kind_cavity;
        const auto found = derived_of(field);
        const bool measured = found != derived.end();
        const id<MTLTexture> texture = measured ? found->texture : borrowed(field.image);
        texture != nil ? reached.push_back(texture) : void();
        const bool unstated = std::is_eq(field.least <=> field.most);
        const std::pair ends{unstated ? 0.0F : field.least, unstated ? 1.0F : field.most};
        field.image = std::bit_cast<void*>(texture.gpuResourceID);
        field.least = sheltered ? 1.0F - ends.first : ends.first;
        field.most = sheltered ? 1.0F - ends.second : ends.second;
        field.scale = sheltered || field.kind == material_field_kind_curvature ? 0.0F : field.scale;
        field.lane = sheltered ? 3U : field.lane;
        return control;
    }

    auto staged(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after) -> void {
        const auto& node = program.nodes[index];
        auto settings = region(tile);
        settings.varied = node.varying.empty() ? 0U : 1U;
        settings.words = static_cast<std::uint32_t>(node.record.size() / sizeof(std::uint32_t));
        settings.controls = static_cast<std::uint32_t>(node.varying.size());
        const auto varied = [&] {
            std::vector<id<MTLAllocation>> reached{};
            const auto controls = node.varying | std::views::transform([&](const material_varying& control) { return resolved(control, reached); }) | std::ranges::to<std::vector>();
            const std::array made{kept("records", record_size * tile_texels), kept("shares", share_size * tile_texels)};
            auto varying = pass("material_varied", tile, {}, {{0U, records[index]}, {3U, before}, {5U, made[0]}, {6U, made[1]}}, settings);
            varying.arguments.push_back({.slot = 4U, .value = std::as_bytes(std::span{controls}) | std::ranges::to<std::vector>()});
            varying.reached = std::move(reached);
            work.add(varying);
            return made;
        };
        const auto [own, shares] = settings.varied != 0U ? varied() : std::array<id<MTLBuffer>, 2U>{records[index], nil};
        work.add(pass(node.stage, tile, {}, {{0U, own}, {3U, before}, {4U, after}, {5U, second}, {6U, shares}}, settings));
    }

    auto formed(const Tile& tile, metal_grid_origin continued, std::size_t count, const Surroundings* around) -> id<MTLBuffer> {
        const auto state = [&](std::size_t surface) { return kept("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(program.slots[surface]), state_size * tile_texels); };
        work.add(pass("material_placed", tile, {borrowed(bake.domain.positions), borrowed(bake.domain.charts)}, {{4U, state(0U)}}, region(tile, continued)));
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            const auto& node = program.nodes[index];
            const id<MTLBuffer> after = state(index + 1U);
            staged(tile, index, state(node.before), node.second != 0U ? state(node.second) : nil, after);
            around != nullptr && index + 1U == program.formed
                ? work.add(pass("material_surrounded", tile, {around->sky, around->curvature, around->ground, around->runoff, around->regions, around->heights}, {{4U, after}}, region(tile)))
                : void();
        });
        return state(count);
    }

    // --- [TILES]

    auto joined(const Tile& tile, std::uint32_t axis, std::uint32_t row, id<MTLBuffer> own, id<MTLBuffer> continuation) -> id<MTLBuffer> {
        auto settings = region(tile, {.x = 0U, .y = row});
        settings.axis = axis;
        settings.cut = cuts[axis].extent;
        work.add(pass("material_closed", tile, {}, {{0U, cuts[axis].path}, {4U, own}, {5U, continuation}}, settings));
        return own;
    }

    auto across(const Tile& tile, std::uint32_t row, std::size_t count, const Surroundings* around) -> id<MTLBuffer> {
        const id<MTLBuffer> own = formed(tile, {.x = 0U, .y = row}, count, around);
        return tile.first.x < cuts[0].extent.x ? joined(tile, 0U, row, own, formed(tile, {.x = 1U, .y = row}, count, around)) : own;
    }

    auto closed(const Tile& tile, std::size_t count, const Surroundings* around) -> id<MTLBuffer> {
        const id<MTLBuffer> own = across(tile, 0U, count, around);
        return tile.first.y < cuts[1].extent.x ? joined(tile, 1U, 0U, own, across(tile, 1U, count, around)) : own;
    }

    auto cut(std::uint32_t axis, metal_grid_origin extent) -> void {
        const auto count = std::size_t{extent.x} * extent.y;
        const id<MTLBuffer> costs = work.memory(count * sizeof(float));
        const id<MTLBuffer> moves = work.memory(count);
        const id<MTLBuffer> path = work.memory(extent.y * sizeof(float));
        auto settings = region({});
        settings.axis = axis;
        settings.cut = extent;
        settings.margin = static_cast<std::uint32_t>(std::ceil(0.5F * feather));
        std::ranges::for_each(axis == 0U ? tiles_over(side, extent.x, extent.y) : tiles_over(side, extent.y, extent.x), [&](const Tile& tile) {
            const id<MTLBuffer> own = across(tile, 0U, program.nodes.size(), nullptr);
            const id<MTLBuffer> continuation = axis == 0U ? formed(tile, {.x = 1U}, program.nodes.size(), nullptr) : across(tile, 1U, program.nodes.size(), nullptr);
            auto placed = settings;
            placed.first = tile.first;
            work.add(pass("material_difference", tile, {}, {{3U, own}, {4U, continuation}, {5U, costs}}, placed));
        });
        const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
            std::ranges::for_each(std::views::indices((extent.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
                auto window = settings;
                window.first.y = step * material_cut_rows;
                window.extent.y = std::min<std::uint32_t>(material_cut_rows, extent.y - window.first.y);
                auto traced = pass(kernel, {.width = threads, .height = 1U}, {}, {{0U, path}, {3U, held}, {4U, moves}, {5U, costs}}, window);
                traced.group = MTLSizeMake(threads, 1U, 1U);
                traced.whole = true;
                work.add(traced);
            });
        };
        stepped("material_cut", extent.x, work.memory(2U * extent.x * sizeof(float)));
        stepped("material_cut_traced", 1U, work.memory(sizeof(std::uint32_t)));
        cuts[axis] = {.path = path, .extent = extent};
    }

    auto search_cuts() -> void {
        const auto narrowest = 2U * static_cast<std::uint32_t>(std::ceil(feather)) + free_columns;
        const auto columns = [&](metal_wrap_mode_code wrap, std::uint32_t length) {
            const auto most = std::min<std::uint32_t>(material_cut_columns, length / 2U);
            const auto wanted = bake.domain.overlap / bake.domain.placement.texel;
            const bool closes = wrap == metal_wrap_mode_code_periodic && wanted > 0.0F && bake.domain.positions == nullptr && most >= narrowest;
            return closes ? std::max(narrowest, static_cast<std::uint32_t>(std::min(wanted, static_cast<float>(most)))) : 0U;
        };
        const auto [width, height] = std::pair{columns(bake.domain.across, bake.domain.width), columns(bake.domain.down, bake.domain.height)};
        width > 0U ? cut(0U, {.x = width, .y = bake.domain.height + height}) : void();
        height > 0U ? cut(1U, {.x = height, .y = bake.domain.width}) : void();
    }

    // --- [RELIEF]

    auto heights() -> id<MTLTexture> {
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(bake.domain.width, bake.domain.height)));
        const id<MTLTexture> made = work.image({.format = MTLPixelFormatR32Float, .extent = MTLSizeMake(bake.domain.width, bake.domain.height, 1U), .levels = levels});
        const id<MTLTexture> rows = [made newTextureViewWithPixelFormat:MTLPixelFormatR32Float textureType:MTLTextureType2DArray levels:NSMakeRange(0U, 1U) slices:NSMakeRange(0U, 1U)];
        std::ranges::for_each(tiles_over(side, bake.domain.width, bake.domain.height), [&](const Tile& tile) { stored(tile, closed(tile, program.formed, nullptr), rows, rows_of(material_property_coat_height), true); });
        std::ranges::for_each(std::views::iota(1UZ, levels), [&](std::size_t level) { relieved("relief_statistics", {level_of(made, level), level_of(made, level - 1U)}, Relief_level{}); });
        return made;
    }

    auto sheltered(id<MTLTexture> relief, float radius) -> id<MTLTexture> {
        const auto& around = bake.environment;
        return relieved("relief_exposure", {image(MTLPixelFormatRGBA16Float, relief.width, relief.height), relief}, Relief_exposure{.domain = domain, .radius = radius, .slices = around.sky_slices, .steps = around.sky_steps});
    }

    auto curved(id<MTLTexture> relief, float radius) -> id<MTLTexture> {
        const id<MTLTexture> convexity = image(MTLPixelFormatRGBA32Float, relief.width, relief.height);
        relieved("relief_curvature", {image(MTLPixelFormatRGBA16Float, relief.width, relief.height), relief, convexity}, Relief_curvature{.domain = domain, .radius = radius});
        return convexity;
    }

    auto weathered(id<MTLTexture> relief, id<MTLTexture> _Nullable sky, id<MTLTexture> runoff) -> id<MTLTexture> {
        const auto& around = bake.environment;
        const id<MTLTexture> hardness = borrowed(around.hardness);
        const id<MTLTexture> supply = borrowed(around.supply);
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(1UZ, std::min(relief.width, relief.height) / coarsest_side)));
        const auto settled = [&](id<MTLTexture> _Nullable coarse, std::size_t level) {
            const auto coarser = [&] { return image(MTLPixelFormatRGBA32Float, std::max(1UZ, relief.width >> level), std::max(1UZ, relief.height >> level)); };
            const std::array grounds{coarser(), coarser()};
            const id<MTLTexture> shares = coarser();
            auto rates = *around.weathering;
            rates.domain = domain;
            rates.domain.texel_size = domain.texel_size * static_cast<float>(1U << level);
            relieved("weathering_begin", {grounds[0], relief, coarse}, rates);
            std::ranges::for_each(std::views::indices(std::size_t{around.weathering_steps}), [&](std::size_t step) {
                const id<MTLTexture> held = grounds[step % 2U];
                relieved("weathering_shares", {shares, held}, rates);
                relieved("weathering_step", {grounds[(step + 1U) % 2U], held, shares, hardness, supply, sky, level == 0U ? runoff : nil}, rates);
            });
            return grounds[around.weathering_steps % 2U];
        };
        return std::ranges::fold_left(std::views::indices(levels) | std::views::reverse, id<MTLTexture>{nil}, settled);
    }

    auto surroundings() -> std::optional<Surroundings> {
        const auto& around = bake.environment;
        const auto fields = bake.domain.placement.texel > 0.0F ? program.fields(material_field_kind_cavity, material_field_kind_curvature) : std::vector<material_field>{};
        const Surroundings given{
            .sky = borrowed(around.sky), .curvature = borrowed(around.curvature), .ground = borrowed(around.ground), .runoff = borrowed(around.runoff), .regions = borrowed(around.regions), .heights = nil
        };
        const bool opens = given.sky == nil && around.sky_radius > 0.0F;
        const bool curves = given.curvature == nil && around.curvature_radius > 0.0F;
        const bool weathers = given.ground == nil && around.weathering != nullptr;
        const auto measured = [&] {
            auto found = given;
            found.heights = heights();
            std::ranges::for_each(fields, [&](const material_field& field) {
                const auto measure = [&] { derived.push_back({.kind = field.kind, .radius = field.radius, .texture = field.kind == material_field_kind_cavity ? sheltered(found.heights, field.radius) : curved(found.heights, field.radius)}); };
                derived_of(field) == derived.end() ? measure() : void();
            });
            found.sky = opens ? sheltered(found.heights, around.sky_radius) : given.sky;
            found.curvature = curves ? curved(found.heights, around.curvature_radius) : given.curvature;
            found.runoff = weathers ? image(MTLPixelFormatRGBA16Float, bake.domain.width, bake.domain.height) : given.runoff;
            found.ground = weathers ? weathered(found.heights, found.sky, found.runoff) : given.ground;
            return found;
        };
        const bool reads = opens || curves || weathers || !fields.empty() || given.ground != nil;
        const bool stated = given.sky != nil || given.curvature != nil || given.runoff != nil || given.regions != nil;
        return reads ? std::optional{measured()} : stated ? std::optional{given} : std::nullopt;
    }

    // --- [OUTPUT]

    auto stored(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> rows, std::uint32_t mask, bool whole) -> void {
        auto settings = region(tile);
        settings.rows = mask;
        settings.whole = whole ? 1U : 0U;
        work.add(pass("material_rows", tile, {rows, borrowed(bake.domain.positions)}, {{3U, state}}, settings));
    }

    auto exported(const Tile& tile, const material_plane& plane, id<MTLTexture> rows, std::uint32_t mask) -> void {
        const id<MTLTexture> output = borrowed(plane.texture);
        const float span = std::is_neq(plane.least <=> plane.most) ? plane.most - plane.least : 1.0F;
        auto settings = region(tile);
        settings.rows = mask;
        settings.property = plane.property;
        settings.lanes = work.library.lanes(plane.property);
        settings.scale = 1.0F / span;
        settings.bias = std::is_neq(plane.least <=> plane.most) ? -plane.least / span : 0.0F;
        work.add(pass(std::ranges::contains(counted_formats, output.pixelFormat) ? "material_export_counts" : "material_export", tile, {output, rows}, {}, settings));
    }

    auto complete() -> void {
        const auto planes = viewed(bake.planes, bake.plane_count);
        const auto wanted = std::ranges::fold_left(planes, 0U, [](std::uint32_t held, const material_plane& plane) static { return held | property_rows(plane.property); });
        const id<MTLTexture> rows = borrowed(bake.rows);
        const id<MTLTexture> read = wanted != 0U ? work.image({.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(side, side, 1U), .slices = static_cast<std::size_t>(std::popcount(wanted))}) : nil;
        search_cuts();
        const auto around = surroundings();
        std::ranges::for_each(tiles_over(side, bake.domain.width, bake.domain.height), [&](const Tile& tile) {
            const id<MTLBuffer> state = closed(tile, program.nodes.size(), around ? &*around : nullptr);
            rows != nil ? stored(tile, state, rows, bake.row_mask, true) : void();
            wanted != 0U ? stored(tile, state, read, wanted, false) : void();
            std::ranges::for_each(planes, [&](const material_plane& plane) { exported(tile, plane, read, wanted); });
        });
    }
};

// --- [REFUSALS] ------------------------------------------------------------------------

auto valid(const material_program& program, const material_bake& bake, float footprint) -> Outcome<> {
    const auto planes = viewed(bake.planes, bake.plane_count);
    const auto& domain = bake.domain;
    const auto& around = bake.environment;
    const auto matches = [&](void* _Nullable texture) { return borrowed(texture).width == domain.width && borrowed(texture).height == domain.height; };
    const std::array optional{domain.positions, domain.charts, around.sky, around.curvature, around.ground, around.runoff, around.regions, bake.rows};
    const bool sampled = footprint > 0.0F;
    const bool traced = around.sky_radius > 0.0F || (!sampled && !program.fields(material_field_kind_cavity).empty());
    const bool relief = traced || around.curvature_radius > 0.0F || around.weathering != nullptr || (!sampled && !program.fields(material_field_kind_curvature).empty());
    const auto most = [program.library.device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U;
    const std::array rules{
        std::pair{domain.width > 0U && domain.height > 0U && domain.width <= most && domain.height <= most, "the domain takes 1 to 16,384 texels a side, or 32,768 from the tenth family of Apple GPUs"},
        std::pair{domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief), "the domain states no meters per texel"},
        std::pair{!traced || (around.sky_slices > 0U && around.sky_slices <= relief_slices && around.sky_steps > 1U && around.sky_steps <= relief_steps), "sky exposure takes 1 to 64 slices and 2 to 256 steps"},
        std::pair{around.weathering == nullptr || (around.weathering_steps > 0U && around.weathering_steps <= std::max(domain.width, domain.height)), "water travels at least 1 texel and at most the longer side of the domain"},
        std::pair{std::ranges::all_of(planes, [&](const material_plane& plane) { return program.library.lanes(plane.property) > 0U; }), "a plane names no property the opened listings hold"},
        std::pair{std::ranges::all_of(planes, matches, &material_plane::texture) && std::ranges::all_of(optional, [&](void* _Nullable texture) { return texture == nullptr || matches(texture); }), "a texture differs from the domain in size"},
        std::pair{bake.rows == nullptr || borrowed(bake.rows).arrayLength >= static_cast<std::size_t>(std::popcount(bake.row_mask)), "the row texture holds fewer slices than row_mask sets"},
    };
    const auto* const broken = std::ranges::find(rules, false, &std::pair<bool, const char*>::first);
    return broken != rules.end() ? failure(Cause::invalid, broken->second) : Outcome<>{};
}

auto within(const material_library& library, const material_node& node, std::size_t index) -> Outcome<> {
    const auto* const stage = library.listing(node.stage);
    const auto record = viewed(static_cast<const std::byte*>(node.record), node.size);
    const auto varying = viewed(node.varying, node.varying_count);
    const auto refused = [&](const std::string& reason) { return failure(Cause::invalid, std::string{node.stage} + ": " + reason); };
    const auto incomplete = [&](const material_varying& control) {
        const auto& field = control.field;
        const bool aligned = control.scalar <= material_scalar_int32 && control.lanes > 0U && control.lanes <= lane_count && control.offset % sizeof(float) == 0U && control.offset + control.lanes * sizeof(float) <= record.size();
        const bool stated = field.kind == material_field_kind_image      ? field.image != nullptr
                            : field.kind == material_field_kind_noise    ? field.scale > 0.0F && field.octaves > 0U
                            : field.kind == material_field_kind_property ? library.lanes(field.property) > 0U
                                                                         : field.kind <= material_field_kind_curvature && field.radius > 0.0F;
        return !aligned || !stated || field.lane > (field.kind == material_field_kind_image ? std::uint32_t{material_field_lane_luminance} : lane_count - 1U);
    };
    const auto absent = [&](const material_parameter& parameter) {
        const std::string_view path{parameter.path};
        const auto part = path.substr(0U, path.ends_with(']') ? path.size() : path.rfind('.') + 1U);
        const auto empty = [&](const material_parameter& other) {
            return !std::string_view{other.path}.starts_with(part) || std::ranges::all_of(record.subspan(other.offset, other.lanes * scalar_size(other.scalar)), [](std::byte held) static { return held == std::byte{}; });
        };
        return !part.empty() && std::ranges::all_of(stage->parameters, empty);
    };
    const auto outside = [&](const material_parameter& parameter) {
        const auto size = scalar_size(parameter.scalar);
        const auto held = [&](std::size_t lane) {
            std::array<std::byte, sizeof(float)> word{};
            std::ranges::copy(record.subspan(parameter.offset + lane * size, size), word.begin());
            return parameter.scalar == material_scalar_float32 ? std::bit_cast<float>(word) : parameter.scalar == material_scalar_int32 ? static_cast<float>(std::bit_cast<std::int32_t>(word)) : static_cast<float>(std::bit_cast<std::uint32_t>(word));
        };
        const auto limited = [&](float value) { return value >= parameter.least && value <= parameter.most; };
        const auto named = [&](float value) { return parameter.case_count == 0U || std::ranges::contains(viewed(parameter.cases, parameter.case_count), value, [](const material_case& known) static { return static_cast<float>(known.value); }); };
        const auto fixed = std::ranges::all_of(std::views::indices(std::size_t{parameter.lanes}), [&](std::size_t lane) { return limited(held(lane)) && named(held(lane)); }) || absent(parameter);
        const auto driven = std::ranges::all_of(varying, [&](const material_varying& control) {
            return std::ranges::all_of(std::views::indices(std::size_t{control.lanes}), [&](std::size_t lane) {
                const auto offset = control.offset + lane * sizeof(float);
                const bool apart = offset + sizeof(float) <= parameter.offset || offset >= parameter.offset + parameter.lanes * size;
                return apart || (control.scalar == parameter.scalar && limited(control.least[lane]) && limited(control.most[lane]));
            });
        });
        return !fixed || !driven;
    };
    const auto limits = [&]() -> Outcome<> {
        const auto found = std::ranges::find_if(stage->parameters, outside);
        return found != stage->parameters.end() ? refused(std::string{found->path} + " leaves its limits " + std::to_string(found->least) + " to " + std::to_string(found->most) + " or varies as another type") : Outcome<>{};
    };
    return stage == nullptr                                                            ? failure(Cause::missing, std::string{node.stage} + " is in no opened listing")
           : node.before > index || node.second > index                                ? refused("reads a surface formed after it")
           : stage->size != record.size()                                              ? refused("the record holds " + std::to_string(record.size()) + " bytes and the shader reads " + std::to_string(stage->size))
           : (stage->surfaces == 2U) != (node.second != 0U)                            ? refused(stage->surfaces == 2U ? "takes a second surface" : "takes one surface")
           : varying.size() > material_most_controls                                   ? refused("varies more controls than one stage can")
           : !varying.empty() && record.size() > material_most_words * sizeof(float)   ? refused("holds a record too long to vary")
           : std::ranges::any_of(varying, incomplete)                                  ? refused("a varying control lies outside the record or its field is incomplete")
                                                                                       : limits();
}

auto worked(const material_program& program, const material_bake& bake, float footprint, std::function<Outcome<>(const Pass&)> send) -> Outcome<> {
    return valid(program, bake, footprint).and_then([&] {
        Work work{.library = program.library, .send = std::move(send)};
        Baking{.work = work, .program = program, .bake = bake, .footprint = footprint}.complete();
        return work.fate;
    });
}

auto baked(const material_program& program, const material_bake& bake, float footprint = 0.0F) -> Outcome<> {
    Schedule schedule{*program.library.machine, program.library.queue, bake.pace};
    return worked(program, bake, footprint, [&](const Pass& pass) { return schedule.run(pass); }).and_then([&] { return schedule.finish(); });
}

auto dispatched(const Pass& pass, id<MTLComputePipelineState> state, id<MTLComputeCommandEncoder> encoder) -> Outcome<> {
    const std::array origin{static_cast<std::uint32_t>(pass.origin.width), static_cast<std::uint32_t>(pass.origin.height), 0U};
    const auto width = state.threadExecutionWidth;
    [encoder setComputePipelineState:state];
    [encoder setBytes:origin.data() length:sizeof origin atIndex:grid_origin_slot];
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) { [encoder setTexture:pass.textures[index] atIndex:index]; });
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> image) { [encoder useResource:static_cast<id<MTLResource>>(image) usage:MTLResourceUsageRead]; });
    return each(pass.arguments, [&](const Argument& argument) {
        const auto bound = [&](id<MTLBuffer> held) { [encoder setBuffer:held offset:0U atIndex:argument.slot]; };
        const auto* const inlined = std::get_if<std::vector<std::byte>>(&argument.value);
        return (inlined != nullptr ? buffer(encoder.device, *inlined) : Outcome<id<MTLBuffer>>{std::get<Range>(argument.value).buffer}).transform(bound);
    }).transform([&] { [encoder dispatchThreads:pass.grid threadsPerThreadgroup:pass.group.value_or(MTLSizeMake(width, state.maxTotalThreadsPerThreadgroup / width, 1U))]; });
}

auto encoded(const material_program& program, const material_bake& bake, id<MTLComputeCommandEncoder> encoder) -> Outcome<> {
    auto& pipelines = program.library.machine->pipelines();
    std::vector<Pass> passes{};
    const auto gathered = [&](const Pass& pass) -> Outcome<> {
        passes.push_back(pass);
        return {};
    };
    const auto sent = [&]() -> Outcome<> {
        const auto costs = passes | std::views::transform([&](const Pass& pass) {
            const auto known = pipelines.known(pass.kernel);
            const auto cost = known ? known->cost : Cost{};
            return Cost{.seconds = cost.seconds * pass.weight * static_cast<double>(pass.grid.width * pass.grid.height), .measured = cost.measured};
        }) | std::ranges::to<std::vector>();
        const auto seconds = std::ranges::fold_left(costs | std::views::transform(&Cost::seconds), 0.0, std::plus{});
        const auto allowed = static_cast<double>(bake.pace.command > 0.0F ? bake.pace.command : scheduling_pace_shared.command);
        const auto texels = static_cast<double>(bake.domain.width) * static_cast<double>(bake.domain.height);
        return std::ranges::contains(costs, 0.0, &Cost::measured) ? failure(Cause::invalid, "no bake has timed every pass of this material yet")
               : seconds > allowed                                ? failure(Cause::invalid, std::format("one command holds {:.0f} texels of this material and the domain {:.0f}", std::floor(texels * allowed / seconds), texels))
                                                                  : each(passes, [&](const Pass& pass) { return pipelines.find(pass.kernel).and_then([&](const auto* pipeline) { return dispatched(pass, pipeline->state, encoder); }); });
    };
    return worked(program, bake, 0.0F, gathered).and_then(sent);
}

}

auto graphics::materials::library_of(material_program& program) -> material_library& { return program.library; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_interface_digest() noexcept -> uint64_t { return material_shaders_interface_digest; }

auto material_error_message_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto material_error_destroy(const material_error* _Nullable error) noexcept -> void { delete error; }

auto material_library_open(uint64_t interface_digest,
    void* device,
    const material_shaders* shaders,
    size_t count,
    const char* _Nullable archives,
    material_library* _Nullable* _Nonnull library,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        const id<MTLDevice> gpu = (__bridge id<MTLDevice>)device;
        const auto opened = [&](std::unique_ptr<graphics::scheduling::Machine> machine) {
            return required([gpu newMTL4CommandQueue], nil, "the device opened no command queue").and_then([&](id<MTL4CommandQueue> queue) {
                auto made = std::make_unique<material_library>(std::move(machine), queue);
                return each(viewed(shaders, count), [&](const material_shaders& source) { return made->open(source); }).transform([&] {
                    made->describe();
                    *library = made.release();
                });
            });
        };
        const auto* const kept = archives;
        return interface_digest != material_interface_digest()
                   ? failure(Cause::unsupported, "the caller was built against another version of materials.h")
                   : graphics::scheduling::Pipelines::open(gpu, kept != nullptr ? kept : "", interface_digest).and_then(graphics::scheduling::Machine::open).and_then(opened);
    }));
}

auto material_library_stages_read(const material_library* library, const material_stage* _Nullable* _Nonnull stages) noexcept -> size_t {
    *stages = library->stages.data();
    return library->stages.size();
}

auto material_library_parts_read(const material_library* library, const material_stage* _Nullable* _Nonnull parts) noexcept -> size_t {
    *parts = library->parts.data();
    return library->parts.size();
}

auto material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels) noexcept -> size_t {
    *channels = library->channels.data();
    return library->channels.size();
}

auto material_library_usage_read(const material_library* library) noexcept -> material_usage {
    const auto [longest, seconds, peak] = library->machine->usage();
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { delete library; }

auto material_program_create(material_library* library, const material_graph* graph, material_program* _Nullable* _Nonnull program, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        const auto nodes = viewed(graph->nodes, graph->count);
        const auto checked = each(std::views::indices(nodes.size()), [&](std::size_t index) { return within(*library, nodes[index], index); });
        const auto kept = [](const material_node& node) static {
            return material_program::Node{
                .stage = node.stage,
                .record = viewed(static_cast<const std::byte*>(node.record), node.size) | std::ranges::to<std::vector>(),
                .varying = viewed(node.varying, node.varying_count) | std::ranges::to<std::vector>(),
                .before = node.before,
                .second = node.second,
            };
        };
        return nodes.empty()                  ? failure(Cause::invalid, "a material takes at least one stage")
               : graph->formed > nodes.size() ? failure(Cause::invalid, "relief reads a node the material does not hold")
                                              : checked.and_then([&] {
                                                    return library->machine->pipelines().prepare(nodes | std::views::transform([](const material_node& node) static { return Kernel{.name = node.stage}; }) | std::ranges::to<std::vector>());
                                                }).transform([&] {
                                                    *program = new material_program{.library = *library, .nodes = nodes | std::views::transform(kept) | std::ranges::to<std::vector>(), .formed = graph->formed > 0U ? graph->formed : nodes.size()};
                                                });
    }));
}

auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->graph; }

auto material_program_bake(material_program* program, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&] { return baked(*program, *bake); }));
}

auto material_program_encode(material_program* program, void* encoder, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(error, contain([&] { return encoded(*program, *bake, (__bridge id<MTLComputeCommandEncoder>)encoder); }));
}

auto material_program_sample(material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(error, contain([&]() -> Outcome<> {
        const auto width = std::max(1UZ, static_cast<std::size_t>(std::ceil(std::sqrt(static_cast<double>(count)))));
        const auto height = (count + width - 1U) / width;
        const auto image = [&] { return texture(program->library.device(), {.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(width, height, 1U)}, MTLResourceStorageModeShared); };
        const auto measured = [&](id<MTLTexture> positions, id<MTLTexture> output) {
            std::vector<simd_float4> held(width * height);
            const auto whole = MTLRegionMake2D(0U, 0U, width, height);
            const auto row = width * sizeof(simd_float4);
            std::ranges::transform(viewed(points, count), held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
            [positions replaceRegion:whole mipmapLevel:0U withBytes:held.data() bytesPerRow:row];
            const material_plane plane{.texture = (__bridge void*)output, .property = property};
            const material_bake bake{
                .domain = {.positions = (__bridge void*)positions, .width = static_cast<std::uint32_t>(width), .height = static_cast<std::uint32_t>(height), .across = metal_wrap_mode_code_clamp, .down = metal_wrap_mode_code_clamp},
                .planes = &plane,
                .plane_count = 1U,
            };
            return baked(*program, bake, footprint).transform([&] {
                [output getBytes:held.data() bytesPerRow:row fromRegion:whole mipmapLevel:0U];
#pragma clang unsafe_buffer_usage begin
                std::ranges::copy(std::as_bytes(std::span{held}.first(count)), static_cast<std::byte*>(static_cast<void*>(values)));
#pragma clang unsafe_buffer_usage end
            });
        };
        return count == 0U ? Outcome<>{} : !(footprint > 0.0F) ? failure(Cause::invalid, "a sample states the width it covers in meters")
                                                               : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { delete program; }
