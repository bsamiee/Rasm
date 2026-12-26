#include "graphics/materials/materials.h"

#include <simd/geometry.h>

#include <bit>
#include <cmath>

#include "graphics/imaging/relief/conversion.h"
#include "graphics/imaging/relief/exposure.h"
#include "graphics/imaging/relief/profiles.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/transport.h"
#include "graphics/imaging/relief/weathering.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/grid.h"

using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::Node;
using graphics::materials::viewed;
using graphics::scheduling::Argument;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::Cost;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Kernel;
using graphics::scheduling::Overloaded;
using graphics::scheduling::Pass;
using graphics::scheduling::Pipeline;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;

// --- [TYPES] ---------------------------------------------------------------------------

struct material_program {
    material_program(material_library& held, std::vector<Node> nodes, std::size_t formed)
        : library{held}, surfaces{std::move(nodes), formed} {}

    std::reference_wrapper<material_library> library;
    graphics::materials::Graph surfaces;
    std::vector<std::size_t> slots{std::ranges::fold_left(std::views::indices(surfaces.nodes.size()), std::vector<std::size_t>{0U}, [this](std::vector<std::size_t> held, std::size_t index) {
        const auto busy = [&](std::size_t slot) { return std::ranges::any_of(std::views::indices(held.size()), [&](std::size_t surface) { return held[surface] == slot && reads(surface, index); }); };
        held.push_back(*std::ranges::find_if_not(std::views::iota(0UZ), busy));
        return held;
    })};

    auto reads(std::size_t surface, std::size_t first) const -> bool {
        return std::ranges::any_of(surfaces.nodes | std::views::drop(first), [surface](const Node& node) { return node.before == surface || (surface > 0U && node.second == surface); });
    }

    auto fields(auto... kinds) const -> std::vector<material_field> {
        return surfaces.nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform(&material_varying::field) | std::views::filter([=](const material_field& field) {
            return (... || (field.kind == kinds));
        }) | std::ranges::to<std::vector>();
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
    id<MTLTexture> _Nullable washed;
};

struct Bound {
    std::size_t slot;
    id<MTLBuffer> _Nullable buffer;
};

struct Weathered {
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
};

struct Beginning {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable distances{};
    id<MTLTexture> _Nullable units{};
    id<MTLTexture> _Nullable cuts{};
    id<MTLTexture> _Nullable lifts{};
};

struct Grouped {
    id<MTLTexture> labels;
    id<MTLBuffer> pieces;
    id<MTLBuffer> regions;
};

struct Work {
    std::reference_wrapper<material_library> library;
    std::function<std::expected<void, Failure>(const Pass&)> send;
    std::expected<void, Failure> fate{};

    auto add(const Pass& pass) -> void {
        fate = fate.and_then([&] { return send(pass); });
    }

    template <typename Made>
    auto kept(const std::expected<Made, Failure>& made) -> Made _Nullable {
        fate = fate.and_then([&] { return made.transform([](const Made&) static {}); });
        return made.value_or(nil);
    }

    auto image(const Shape& shape) -> id<MTLTexture> { return kept(texture(library.get().device(), shape)); }

    auto memory(std::size_t length) -> id<MTLBuffer> { return kept(buffer(library.get().device(), length)); }

    auto uploaded(std::span<const std::byte> held) -> id<MTLBuffer> { return kept(buffer(library.get().device(), held)); }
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
constexpr auto reach_share = 1.0F / 16.0F;
constexpr auto texels_a_region = 16UZ;
constexpr auto usual_directions = 8U;
constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};
constexpr auto lane_count = std::uint32_t{sizeof(simd_float4) / sizeof(float)};

auto level_of(id<MTLTexture> texture, std::size_t level) -> id<MTLTexture> {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, 1U) slices:NSMakeRange(0U, 1U)];
}

auto levels_from(id<MTLTexture> texture, std::size_t level) -> id<MTLTexture> {
    return [texture newTextureViewWithPixelFormat:texture.pixelFormat textureType:MTLTextureType2D levels:NSMakeRange(level, texture.mipmapLevelCount - level) slices:NSMakeRange(0U, 1U)];
}

auto kernel_of(const std::string& stage, bool varied) -> std::string { return varied ? stage + "_varied" : stage; }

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
    }) | std::ranges::to<std::vector>();
}

// --- [BAKING] --------------------------------------------------------------------------

struct Baking {
    Work work;
    std::reference_wrapper<const material_program> program;
    material_bake bake;
    Relief_domain domain{.texel_size = bake.domain.placement.texel, .across = bake.domain.across, .down = bake.domain.down};
    std::size_t state_size{work.library.get().binding("material_placed", 4U).bufferDataSize};
    std::size_t share_size{work.library.get().binding("material_varied", 6U).bufferDataSize};
    std::size_t value_size{std::ranges::fold_left(
        program.get().surfaces.nodes, 0UZ, [](std::size_t held, const Node& node) static { return std::max(held, words_of(node.varying) * sizeof(std::uint32_t)); })};
    std::uint32_t side{std::min(largest_tile,
        std::bit_floor(static_cast<std::uint32_t>(
            std::sqrt(state_share* static_cast<double>(work.library.get().device().recommendedMaxWorkingSetSize)
                      / static_cast<double>((bake.domain.overlap > 0.0F ? 4U : 1U) * (std::ranges::max(program.get().slots) + 1U) * state_size + value_size + share_size)))))};
    float footprint{};
    std::size_t tile_texels{std::size_t{side} * side};
    std::vector<id<MTLBuffer>> records{program.get().surfaces.nodes | std::views::transform([this](const Node& node) { return work.uploaded(node.record); }) | std::ranges::to<std::vector>()};
    std::vector<Derived> derived{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch{};
    std::array<Cut, 2U> cuts{};
    Beginning begun{};
    material_given given{bake.environment.given};
    material_passes passes{bake.environment.passes};
    MTLSize raster{MTLSizeMake(bake.domain.width, bake.domain.height, 1U)};
    float feather{std::max(1.0F,
        std::min(bake.domain.feather / bake.domain.placement.texel,
            0.5F * (static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bake.domain.width / 2U, bake.domain.height / 2U})) - float{free_columns})))};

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

    static auto pass(std::string kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, std::initializer_list<Bound> buffers, const Material_region& constants) -> Pass {
        std::vector<Argument> arguments{{.slot = 2U, .value = bytes(constants)}};
        std::ranges::for_each(buffers,
            [&](const Bound& bound) { arguments.append_range(filled(bound.buffer).transform([&](id<MTLBuffer> held) { return Argument{.slot = bound.slot, .value = Range{.buffer = held}}; })); });
        return {
            .kernel = {.name = std::move(kernel)},
            .grid = MTLSizeMake(tile.width, tile.height, 1U),
            .origin = MTLSizeMake(tile.first.x, tile.first.y, 0U),
            .textures = std::move(textures),
            .arguments = std::move(arguments),
        };
    }

    auto ran(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<Argument> arguments) -> void {
        arguments.insert(arguments.end(), std::ranges::contains(arguments, 1U, &Argument::slot) ? 0U : 1U, Argument{.slot = 1U, .value = bytes(domain)});
        work.add({.kernel = {.name = std::move(kernel)}, .grid = grid, .textures = std::move(textures), .arguments = std::move(arguments)});
    }

    auto relieve(std::string kernel, std::vector<id<MTLTexture> _Nullable> textures, const auto&... settings) -> void {
        std::vector<Argument> arguments{};
        (arguments.push_back({.slot = arguments.size(), .value = bytes(settings)}), ...);
        const auto grid = MTLSizeMake(textures.front().width, textures.front().height, 1U);
        ran(std::move(kernel), grid, std::move(textures), std::move(arguments));
    }

    auto relieved(std::string kernel, std::vector<id<MTLTexture> _Nullable> textures, const auto&... settings) -> id<MTLTexture> {
        const id<MTLTexture> output = textures.front();
        relieve(std::move(kernel), std::move(textures), settings...);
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
        reached.insert(reached.end(), texture != nil ? 1U : 0U, texture);
        const bool unstated = std::is_eq(field.least <=> field.most);
        const std::pair ends{unstated ? 0.0F : field.least, unstated ? 1.0F : field.most};
        field.image = std::bit_cast<void*>(texture.gpuResourceID);
        field.least = sheltered ? 1.0F - ends.first : ends.first;
        field.most = sheltered ? 1.0F - ends.second : ends.second;
        field.scale = sheltered || field.kind == material_field_kind_curvature ? 0.0F : field.scale;
        field.lane = sheltered ? 3U : field.lane;
        return control;
    }

    static auto words_of(std::span<const material_varying> controls) -> std::size_t {
        return std::ranges::fold_left(controls, 0UZ, [](std::size_t held, const material_varying& control) static { return held + control.lanes; });
    }

    auto staged(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after) -> void {
        const auto& node = program.get().surfaces.nodes[index];
        auto settings = region(tile);
        settings.words = static_cast<std::uint32_t>(words_of(node.varying));
        settings.controls = static_cast<std::uint32_t>(node.varying.size());
        const id<MTLBuffer> values = settings.words > 0U ? kept("values", value_size * tile_texels) : nil;
        const id<MTLBuffer> shares = settings.words > 0U ? kept("shares", share_size * tile_texels) : nil;
        std::vector<id<MTLAllocation>> reached{};
        const auto controls = node.varying | std::views::transform([&](const material_varying& control) { return resolved(control, reached); }) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::indices(controls.size()), [&](std::size_t control) {
            auto own = settings;
            own.word = static_cast<std::uint32_t>(words_of(std::span{controls}.first(control)));
            own.led = controls[control].offset == 0U ? 1U : 0U;
            auto varying = pass("material_varied", tile, {}, {{.slot = 3U, .buffer = before}, {.slot = 5U, .buffer = values}, {.slot = 6U, .buffer = shares}}, own);
            varying.arguments.push_back({.slot = 4U, .value = bytes(controls[control])});
            varying.reached = reached;
            work.add(varying);
        });
        settings.led = std::ranges::contains(controls, 0U, &material_varying::offset) ? 1U : 0U;
        auto forming = pass(kernel_of(node.stage, !controls.empty()),
            tile,
            {},
            {{.slot = 0U, .buffer = records[index]},
                {.slot = 3U, .buffer = before},
                {.slot = 4U, .buffer = after},
                {.slot = 5U, .buffer = second},
                {.slot = 6U, .buffer = shares},
                {.slot = 7U, .buffer = values}},
            settings);
        forming.arguments.insert(forming.arguments.end(), controls.empty() ? 0U : 1U, Argument{.slot = 1U, .value = std::as_bytes(std::span{controls}) | std::ranges::to<std::vector>()});
        work.add(forming);
    }

    auto formed(const Tile& tile, metal_grid_origin continued, std::size_t count, std::optional<const Surroundings&> around) -> id<MTLBuffer> {
        const auto state = [&](std::size_t surface) {
            return kept("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(program.get().slots[surface]), state_size * tile_texels);
        };
        work.add(pass("material_placed",
            tile,
            {borrowed(bake.domain.positions), borrowed(bake.domain.charts), begun.relief, begun.distances, begun.units, begun.cuts, begun.lifts},
            {{.slot = 4U, .buffer = state(0U)}},
            region(tile, continued)));
        auto surrounded = region(tile);
        surrounded.finest = passes.finest;
        surrounded.lane = passes.wash != nullptr ? passes.wash->lane : 0U;
        const auto known = [&](std::size_t surface) { return surface == program.get().surfaces.formed ? around : std::nullopt; };
        const auto surround = [&](std::size_t surface) {
            std::ranges::for_each(known(surface), [&](const Surroundings& held) {
                work.add(pass(
                    "material_surrounded", tile, {held.sky, held.curvature, held.ground, held.runoff, held.regions, held.heights, held.washed}, {{.slot = 4U, .buffer = state(surface)}}, surrounded));
            });
        };
        surround(0U);
        std::ranges::for_each(std::views::indices(count), [&](std::size_t index) {
            const auto& node = program.get().surfaces.nodes[index];
            const id<MTLBuffer> after = state(index + 1U);
            staged(tile, index, state(node.before), node.second != 0U ? state(node.second) : nil, after);
            surround(index + 1U);
        });
        return state(count);
    }

    // --- [TILES]

    auto joined(const Tile& tile, std::uint32_t axis, std::uint32_t row, id<MTLBuffer> own, id<MTLBuffer> continuation) -> id<MTLBuffer> {
        auto settings = region(tile, {.x = 0U, .y = row});
        settings.axis = axis;
        settings.cut = cuts[axis].extent;
        work.add(pass("material_closed", tile, {}, {{.slot = 0U, .buffer = cuts[axis].path}, {.slot = 4U, .buffer = own}, {.slot = 5U, .buffer = continuation}}, settings));
        return own;
    }

    auto across(const Tile& tile, std::uint32_t row, std::size_t count, std::optional<const Surroundings&> around) -> id<MTLBuffer> {
        const id<MTLBuffer> own = formed(tile, {.x = 0U, .y = row}, count, around);
        return tile.first.x < cuts[0].extent.x ? joined(tile, 0U, row, own, formed(tile, {.x = 1U, .y = row}, count, around)) : own;
    }

    auto closed(const Tile& tile, std::size_t count, std::optional<const Surroundings&> around) -> id<MTLBuffer> {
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
            const id<MTLBuffer> own = across(tile, 0U, program.get().surfaces.nodes.size(), std::nullopt);
            const id<MTLBuffer> continuation =
                axis == 0U ? formed(tile, {.x = 1U}, program.get().surfaces.nodes.size(), std::nullopt) : across(tile, 1U, program.get().surfaces.nodes.size(), std::nullopt);
            auto placed = settings;
            placed.first = tile.first;
            work.add(pass("material_difference", tile, {}, {{.slot = 3U, .buffer = own}, {.slot = 4U, .buffer = continuation}, {.slot = 5U, .buffer = costs}}, placed));
        });
        const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
            std::ranges::for_each(std::views::indices((extent.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
                auto window = settings;
                window.first.y = step * material_cut_rows;
                window.extent.y = std::min<std::uint32_t>(material_cut_rows, extent.y - window.first.y);
                auto traced = pass(
                    kernel, {.width = threads, .height = 1U}, {}, {{.slot = 0U, .buffer = path}, {.slot = 3U, .buffer = held}, {.slot = 4U, .buffer = moves}, {.slot = 5U, .buffer = costs}}, window);
                traced.group = MTLSizeMake(threads, 1U, 1U);
                traced.whole = true;
                work.add(traced);
            });
        };
        stepped("material_cut", extent.x, work.memory(2UZ * extent.x * sizeof(float)));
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
        const auto height = columns(bake.domain.down, bake.domain.height);
        const std::array wanted{metal_grid_origin{.x = columns(bake.domain.across, bake.domain.width), .y = bake.domain.height + height}, metal_grid_origin{.x = height, .y = bake.domain.width}};
        std::ranges::for_each(
            std::views::indices(std::uint32_t{wanted.size()}) | std::views::filter([&](std::uint32_t axis) { return wanted[axis].x > 0U; }), [&](std::uint32_t axis) { cut(axis, wanted[axis]); });
    }

    // --- [RELIEF]

    auto written(std::span<const material_plane> planes, std::size_t count, std::optional<const Surroundings&> around, id<MTLTexture> _Nullable whole) -> void {
        const auto wanted = std::ranges::fold_left(planes, 0U, [](std::uint32_t held, const material_plane& plane) static { return held | property_rows(plane.property); });
        const id<MTLTexture> rows =
            wanted != 0U ? work.image({.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(side, side, 1U), .slices = static_cast<std::size_t>(std::popcount(wanted))}) : nil;
        const auto tiles = [&] { return planes.empty() && whole == nil ? std::vector<Tile>{} : tiles_over(side, bake.domain.width, bake.domain.height); };
        std::ranges::for_each(tiles(), [&](const Tile& tile) {
            const id<MTLBuffer> state = closed(tile, count, around);
            std::ranges::for_each(filled(whole), [&](id<MTLTexture> held) { stored(tile, state, held, bake.row_mask, true); });
            std::ranges::for_each(filled(rows), [&](id<MTLTexture> held) { stored(tile, state, held, wanted, false); });
            std::ranges::for_each(planes, [&](const material_plane& plane) { exported(tile, plane, rows, wanted); });
        });
    }

    auto risen(id<MTLTexture> normals) -> id<MTLTexture> {
        std::vector rises{relieved("relief_rises", {image(MTLPixelFormatRG32Float, raster.width, raster.height), normals})};
        std::ranges::for_each(std::views::indices(std::bit_width(std::max(raster.width, raster.height) - 1U)), [&](auto) {
            const id<MTLTexture> finer = rises.back();
            rises.push_back(relieved("relief_rises_reduced", {image(MTLPixelFormatRG32Float, (finer.width + 1U) / 2U, (finer.height + 1U) / 2U), finer}));
        });
        const auto solved = std::ranges::fold_left(rises | std::views::reverse, id<MTLTexture>{nil}, [&](id<MTLTexture> _Nullable coarse, id<MTLTexture> rise) {
            return relieved("relief_heights", {image(MTLPixelFormatR32Float, rise.width, rise.height), rise, coarse});
        });
        const auto settings = passes.relaxation != nullptr ? *passes.relaxation : usual_relaxation;
        return std::ranges::fold_left(std::views::indices(settings.passes), solved, [&](id<MTLTexture> held, auto) {
            return relieved("relief_relaxation", {image(MTLPixelFormatR32Float, raster.width, raster.height), rises.front(), held}, settings);
        });
    }

    auto sheltered(id<MTLTexture> relief, float radius) -> id<MTLTexture> {
        const auto stated = passes.exposure != nullptr ? *passes.exposure : Relief_exposure{};
        const auto reach = reach_share * std::min(domain.texel_size.x * static_cast<float>(raster.width), domain.texel_size.y * static_cast<float>(raster.height));
        return relieved("relief_exposure",
            {image(MTLPixelFormatRGBA16Float, relief.width, relief.height), relief},
            Relief_exposure{.radius = radius > 0.0F ? radius : reach, .slices = stated.slices > 0U ? stated.slices : usual_directions, .steps = stated.steps > 0U ? stated.steps : usual_directions});
    }

    auto curved(id<MTLTexture> relief, float radius) -> id<MTLTexture> {
        return relieved("relief_curvature", {image(MTLPixelFormatRGBA32Float, relief.width, relief.height), relief}, Relief_curvature{.radius = radius});
    }

    // --- [REGIONS]

    auto grouped(id<MTLTexture> values, Region_rule rule) -> Grouped {
        const auto texels = raster.width * raster.height;
        rule.step = rule.step > 0.0F ? rule.step : INFINITY;
        rule.capacity = 1U + static_cast<std::uint32_t>(std::min(texels, rule.capacity > 0U ? std::size_t{rule.capacity} : texels / texels_a_region + 1U));
        const auto lines = std::max(raster.width, raster.height);
        const Grouped made{
            .labels = work.image({.format = MTLPixelFormatR32Uint, .extent = raster, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic}),
            .pieces = work.memory(rule.capacity * sizeof(Region_piece)),
            .regions = work.memory(rule.capacity * sizeof(Region))
        };
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = bytes(rule)},
            {.slot = 2U, .value = Range{.buffer = work.memory((raster.height + 1U) * sizeof(Region_tally))}},
            {.slot = 3U, .value = Range{.buffer = made.pieces}},
            {.slot = 4U, .value = Range{.buffer = work.memory(lines * region_seam_lines * sizeof(Region_link))}},
            {.slot = 5U, .value = Range{.buffer = made.regions}}
        };
        const auto rows = MTLSizeMake(raster.height, 1U, 1U);
        const auto entries = MTLSizeMake(rule.capacity, 1U, 1U);
        const std::array joined{std::pair{"region_joins", raster}, std::pair{"region_roots", rows}, std::pair{"region_offsets", MTLSizeMake(1U, 1U, 1U)}};
        const auto run = [&](const auto& step) { ran(step.first, step.second, {values, nil, made.labels}, arguments); };
        run(std::pair{"region_runs", rows});
        std::ranges::for_each(joined, run);
        std::ranges::for_each(joined, run);
        std::ranges::for_each(
            std::array{
                std::pair{"region_numbers", rows},
                std::pair{"region_seams", MTLSizeMake(lines, rule.diagonal != 0U ? std::size_t{region_seam_lines} : 2UZ, 1U)},
                std::pair{"region_places", entries},
                std::pair{"region_measures", rows},
                std::pair{"region_shapes", entries}
            },
            run);
        return made;
    }

    auto framed(const Grouped& groups, const Region_stock& stock, id<MTLTexture> _Nullable cut_from, id<MTLTexture> _Nullable lifts) -> id<MTLTexture> {
        const id<MTLTexture> numbers = image(cut_from != nil ? MTLPixelFormatRG32Uint : MTLPixelFormatR32Uint, raster.width, raster.height);
        ran("region_frames",
            raster,
            {numbers, nil, groups.labels, cut_from, lifts},
            {{.slot = 0U, .value = bytes(stock)}, {.slot = 3U, .value = Range{.buffer = groups.pieces}}, {.slot = 5U, .value = Range{.buffer = groups.regions}}});
        return numbers;
    }

    auto outlined(const material_outline& outline) -> Beginning {
        const auto level = outline.level > 0.0F ? outline.level : 0.5F;
        const auto texels = raster.width * raster.height;
        const id<MTLTexture> mask = borrowed(outline.mask);
        const id<MTLTexture> distances = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = bytes(Relief_boundary{.level = level, .channel = outline.channel})},
            {.slot = 2U, .value = Range{.buffer = work.memory(texels * 2U * sizeof(std::uint16_t))}},
            {.slot = 3U, .value = Range{.buffer = work.memory(texels * 8U * sizeof(std::uint16_t))}},
            {.slot = 4U, .value = Range{.buffer = work.memory(texels * sizeof(std::uint32_t))}},
            {.slot = 5U, .value = Range{.buffer = work.memory(texels * sizeof(std::uint16_t))}}
        };
        std::ranges::for_each(
            std::array{
                std::pair{"boundary_edges", raster},
                std::pair{"boundary_rows", MTLSizeMake(raster.height, 2U, 1U)},
                std::pair{"boundary_columns", MTLSizeMake(raster.width, 2U, 1U)},
                std::pair{"boundary_distances", raster}
            },
            [&](const auto& step) { ran(step.first, step.second, {mask, distances}, arguments); });
        const auto groups = grouped(mask, {.low = level, .high = INFINITY, .channel = outline.channel, .diagonal = outline.diagonal, .capacity = outline.capacity});
        const id<MTLTexture> cut_from = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        const id<MTLTexture> lifts = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        return {.distances = distances, .units = framed(groups, outline.stock, cut_from, lifts), .cuts = cut_from, .lifts = lifts};
    }

    auto begin() -> void {
        begun = passes.outline != nullptr ? outlined(*passes.outline) : Beginning{};
        begun.relief = given.relief != nullptr ? borrowed(given.relief) : given.normals != nullptr ? risen(borrowed(given.normals)) : nil;
    }

    // --- [WEATHER]

    auto weathered(id<MTLTexture> relief, id<MTLTexture> _Nullable sky) -> Weathered {
        const auto& stated = *passes.weathering;
        const id<MTLTexture> hardness = borrowed(given.hardness);
        const id<MTLTexture> supply = borrowed(given.supply);
        const auto shorter = std::min(raster.width, raster.height);
        const auto steps = stated.steps > 0U ? std::size_t{stated.steps} : std::max(1UZ, shorter / 16U);
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(1UZ, shorter / coarsest_side)));
        const auto texel = std::sqrt(domain.texel_size.x * domain.texel_size.y);
        const auto smoothed = std::min(levels - 1U, static_cast<std::size_t>(std::log2(std::max(1.0F, stated.scale / texel))));
        const bool windy = simd_length_squared(simd_make_float2(stated.wind.x, stated.wind.y)) > 0.0F;
        const auto sized = [&](MTLPixelFormat format, std::size_t level) { return image(format, std::max(1UZ, raster.width >> level), std::max(1UZ, raster.height >> level)); };
        const auto spread = [&](std::size_t level) { return Relief_domain{.texel_size = domain.texel_size * static_cast<float>(1U << level), .across = domain.across, .down = domain.down}; };
        const id<MTLTexture> runoff = sized(MTLPixelFormatRGBA16Float, smoothed);
        const auto settled = [&](id<MTLTexture> _Nullable coarse, std::size_t level) {
            const std::array grounds{sized(MTLPixelFormatRGBA32Float, level), sized(MTLPixelFormatRGBA32Float, level)};
            const id<MTLTexture> shares = sized(MTLPixelFormatRGBA16Float, level);
            const auto over = spread(level);
            const id<MTLTexture> winds = windy ? relieved("weathering_wind", {sized(MTLPixelFormatR16Float, level), levels_from(relief, level)}, stated, over) : nil;
            relieve("weathering_begin", {grounds[0], relief, coarse}, stated, over);
            std::ranges::for_each(std::views::indices(steps), [&](std::size_t step) {
                const id<MTLTexture> held = grounds[step % 2U];
                relieve("weathering_shares", {shares, held, winds}, stated, over);
                relieve("weathering_step", {grounds[(step + 1U) % 2U], held, shares, hardness, supply, sky, level == smoothed ? runoff : nil, winds}, stated, over);
            });
            return grounds[steps % 2U];
        };
        const auto ground = std::ranges::fold_left(std::views::iota(smoothed, levels) | std::views::reverse, id<MTLTexture>{nil}, settled);
        return {.ground = smoothed > 0U ? relieved("weathering_begin", {sized(MTLPixelFormatRGBA32Float, 0U), relief, ground}, stated) : ground, .runoff = runoff};
    }

    auto washed(id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash) -> id<MTLTexture> {
        constexpr auto sources = std::size_t{relief_planes};
        const id<MTLTexture> flow = relieved("relief_downslope", {image(MTLPixelFormatRG16Float, raster.width, raster.height), relief}, wash.slope);
        std::vector<id<MTLTexture> _Nullable> textures(2U * sources + 1U, nil);
        textures[0] = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        textures[sources] = taken;
        textures[2U * sources] = flow;
        auto path = wash.path;
        path.channel = wash.lane;
        path.steps = path.steps > 0U ? path.steps : usual_directions;
        return relieved("relief_transport", std::move(textures), path);
    }

    auto surroundings() -> std::optional<Surroundings> {
        const auto fields = bake.domain.placement.texel > 0.0F ? program.get().fields(material_field_kind_cavity, material_field_kind_curvature) : std::vector<material_field>{};
        const bool opens = given.sky == nullptr && passes.exposure != nullptr;
        const bool curves = given.curvature == nullptr && passes.finest > 0.0F;
        const bool weathers = given.ground == nullptr && passes.weathering != nullptr;
        const bool washes = passes.wash != nullptr;
        const bool groups = given.regions == nullptr && passes.grouping != nullptr;
        const bool reads = opens || curves || weathers || washes || !fields.empty() || given.ground != nullptr;
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(raster.width, raster.height)));
        const id<MTLTexture> heights = reads ? work.image({.format = MTLPixelFormatR32Float, .extent = raster, .levels = levels}) : nil;
        const id<MTLTexture> relief = reads ? level_of(heights, 0U) : nil;
        const id<MTLTexture> taken = washes ? image(MTLPixelFormatRGBA32Float, raster.width, raster.height) : nil;
        const id<MTLTexture> divided = groups ? image(MTLPixelFormatRGBA32Float, raster.width, raster.height) : nil;
        const std::array formed{
            material_plane{.texture = (__bridge void*)relief, .property = material_property_coat_height},
            material_plane{.texture = (__bridge void*)taken, .property = washes ? passes.wash->property : material_property_base},
            material_plane{.texture = (__bridge void*)divided, .property = groups ? passes.grouping->property : material_property_base}
        };
        const auto planes = formed | std::views::filter([](const material_plane& plane) static { return plane.texture != nullptr; }) | std::ranges::to<std::vector>();
        written(planes, program.get().surfaces.formed, std::nullopt, nil);
        std::ranges::for_each(
            std::views::iota(1UZ, reads ? levels : 1UZ), [&](std::size_t level) { relieve("relief_statistics", {level_of(heights, level), level_of(heights, level - 1U)}, Relief_level{}); });
        std::ranges::for_each(fields | std::views::filter([&](const material_field& field) { return derived_of(field) == derived.end(); }), [&](const material_field& field) {
            derived.push_back({.kind = field.kind, .radius = field.radius, .texture = field.kind == material_field_kind_cavity ? sheltered(heights, field.radius) : curved(heights, field.radius)});
        });
        const auto grouping = [&](const material_grouping& rule) {
            return framed(grouped(divided, {.low = rule.low, .high = rule.high, .step = rule.step, .channel = rule.lane, .diagonal = rule.diagonal, .capacity = rule.capacity}), {}, nil, nil);
        };
        const id<MTLTexture> sky = opens ? sheltered(heights, passes.exposure->radius) : borrowed(given.sky);
        const auto [ground, runoff] = weathers ? weathered(heights, sky) : Weathered{.ground = borrowed(given.ground), .runoff = borrowed(given.runoff)};
        const Surroundings found{
            .sky = sky,
            .curvature = borrowed(given.curvature),
            .ground = ground,
            .runoff = given.runoff != nullptr ? borrowed(given.runoff) : runoff,
            .regions = groups ? grouping(*passes.grouping) : borrowed(given.regions),
            .heights = heights,
            .washed = washes ? washed(heights, taken, *passes.wash) : nil
        };
        const bool stated = found.sky != nil || found.curvature != nil || found.runoff != nil || found.regions != nil;
        return reads || stated ? std::optional{found} : std::nullopt;
    }

    // --- [OUTPUT]

    auto stored(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> rows, std::uint32_t mask, bool whole) -> void {
        auto settings = region(tile);
        settings.rows = mask;
        settings.whole = whole ? 1U : 0U;
        work.add(pass("material_rows", tile, {rows, borrowed(bake.domain.positions)}, {{.slot = 3U, .buffer = state}}, settings));
    }

    auto exported(const Tile& tile, const material_plane& plane, id<MTLTexture> rows, std::uint32_t mask) -> void {
        const id<MTLTexture> output = borrowed(plane.texture);
        const float span = std::is_neq(plane.least <=> plane.most) ? plane.most - plane.least : 1.0F;
        auto settings = region(tile);
        settings.rows = mask;
        settings.property = plane.property;
        settings.lanes = work.library.get().lanes(plane.property);
        settings.scale = 1.0F / span;
        settings.bias = std::is_neq(plane.least <=> plane.most) ? -plane.least / span : 0.0F;
        work.add(pass(std::ranges::contains(counted_formats, output.pixelFormat) ? "material_export_counts" : "material_export", tile, {output, rows}, {}, settings));
    }

    auto padded(id<MTLTexture> donors_of, std::span<const material_plane> planes, std::span<const id<MTLTexture>> exports) -> void {
        const auto texels = raster.width * raster.height * sizeof(std::uint32_t);
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = Range{.buffer = work.memory(texels)}},
            {.slot = 1U, .value = Range{.buffer = work.memory(texels)}},
            {.slot = 2U, .value = Range{.buffer = work.memory(texels)}},
            {.slot = 3U, .value = bytes(bake.domain.padding * bake.domain.padding)}
        };
        ran("atlas_rows", MTLSizeMake(raster.height, 2U, 1U), {donors_of}, arguments);
        ran("atlas_nearest", MTLSizeMake(raster.width, 1U, 1U), {donors_of}, arguments);
        std::ranges::for_each(
            std::views::zip(planes, exports) | std::views::filter([](const auto& pair) static { return std::get<0>(pair).property != material_property_coverage; }), [&](const auto& pair) {
                const auto& [plane, made] = pair;
                std::vector<id<MTLTexture> _Nullable> textures(relief_planes + 1U, nil);
                textures.front() = borrowed(plane.texture);
                textures.back() = made;
                ran(std::ranges::contains(counted_formats, made.pixelFormat) ? "chart_padding_counts" : "chart_padding", raster, std::move(textures), arguments);
            });
    }

    auto complete() -> std::expected<void, Failure> {
        const auto stated = viewed(bake.planes, bake.plane_count);
        const bool pads = bake.domain.padding > 0U && bake.domain.positions != nullptr;
        const auto charted = [&] { return pads ? filled(borrowed(bake.domain.positions)) : std::nullopt; };
        const auto exports = stated | std::views::transform([&](const material_plane& plane) {
            const id<MTLTexture> output = borrowed(plane.texture);
            return pads && plane.property != material_property_coverage ? image(output.pixelFormat, raster.width, raster.height) : output;
        }) | std::ranges::to<std::vector>();
        const auto planes = std::views::zip(stated, exports) | std::views::transform([](const auto& pair) static {
            const auto& [plane, made] = pair;
            return material_plane{.texture = (__bridge void*)made, .property = plane.property, .least = plane.least, .most = plane.most, .reserved = 0U};
        }) | std::ranges::to<std::vector>();
        begin();
        search_cuts();
        const auto around = surroundings();
        written(planes, program.get().surfaces.nodes.size(), around, borrowed(bake.rows));
        std::ranges::for_each(charted(), [&](id<MTLTexture> positions) { padded(positions, stated, exports); });
        return work.fate;
    }
};

// --- [REFUSALS] ------------------------------------------------------------------------

auto valid(const material_program& program, const material_bake& bake, float footprint) -> std::expected<void, Failure> {
    const auto planes = viewed(bake.planes, bake.plane_count);
    const auto& domain = bake.domain;
    const auto matches = [&](void* _Nullable texture) { return borrowed(texture).width == domain.width && borrowed(texture).height == domain.height; };
    const auto& [given, passes] = bake.environment;
    const auto* const outline = passes.outline;
    const std::array optional{
        domain.positions, domain.charts, given.relief, given.normals, given.sky, given.curvature, given.ground, given.runoff, given.regions, outline != nullptr ? outline->mask : nullptr, bake.rows
    };
    const bool sampled = footprint > 0.0F;
    const auto search = passes.exposure != nullptr ? *passes.exposure : Relief_exposure{};
    const bool relief = passes.exposure != nullptr || passes.finest > 0.0F || passes.weathering != nullptr || passes.wash != nullptr || passes.outline != nullptr || passes.grouping != nullptr
                        || given.normals != nullptr || (!sampled && !program.fields(material_field_kind_cavity, material_field_kind_curvature).empty());
    const auto most = [program.library.get().device() supportsFamily:MTLGPUFamilyApple10] ? 32768U : 16384U;
    const std::array rules{
        std::pair{
            domain.width > 0U && domain.height > 0U && domain.width <= most && domain.height <= most, "the domain takes 1 to 16,384 texels a side, or 32,768 from the tenth family of Apple GPUs"
        },
        std::pair{domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief), "the domain states no meters per texel"},
        std::pair{search.slices <= relief_slices && search.steps <= relief_steps && search.steps != 1U, "sky exposure takes up to 64 slices and 2 to 256 steps, 0 for the usual count"},
        std::pair{passes.weathering == nullptr || passes.weathering->steps <= std::max(domain.width, domain.height), "water travels at most the longer side of the domain"},
        std::pair{domain.padding <= 32767U, "padding reaches at most 32,767 texels"},
        std::pair{outline == nullptr || outline->mask != nullptr, "an outline states no mask"},
        std::pair{
            outline == nullptr || std::max(domain.width, domain.height) <= (domain.across == metal_wrap_mode_code_periodic || domain.down == metal_wrap_mode_code_periodic ? 16384U : 32767U),
            "a drawn outline takes 16,384 texels a side where it repeats and 32,767 elsewhere"
        },
        std::pair{
            (passes.wash == nullptr || program.library.get().lanes(passes.wash->property) > passes.wash->lane)
                && (passes.grouping == nullptr || program.library.get().lanes(passes.grouping->property) > passes.grouping->lane),
            "wash and grouping read a lane their property does not have"
        },
        std::pair{std::ranges::all_of(planes, [&](const material_plane& plane) { return program.library.get().lanes(plane.property) > 0U; }), "a plane names no property the opened listings hold"},
        std::pair{
            std::ranges::all_of(planes, matches, &material_plane::texture) && std::ranges::all_of(optional, [&](void* _Nullable texture) { return texture == nullptr || matches(texture); }),
            "a texture differs from the domain in size"
        },
        std::pair{bake.rows == nullptr || borrowed(bake.rows).arrayLength >= static_cast<std::size_t>(std::popcount(bake.row_mask)), "the row texture holds fewer slices than row_mask sets"},
    };
    const auto* const broken = std::ranges::find(rules, false, &std::pair<bool, const char*>::first);
    return broken != rules.end() ? failure(Cause::invalid, broken->second) : std::expected<void, Failure>{};
}

auto within(const material_library& library, const material_node& node, std::size_t index) -> std::expected<void, Failure> {
    const auto stage = library.listing(node.stage);
    const auto record = viewed(static_cast<const std::byte*>(node.record), node.size);
    const auto varying = viewed(node.varying, node.varying_count);
    const auto refused = [&](const std::string& reason) { return failure(Cause::invalid, std::string{node.stage} + ": " + reason); };
    const auto incomplete = [&](const material_varying& control) {
        const auto& field = control.field;
        const bool aligned = control.scalar <= material_scalar_int32 && control.lanes > 0U && control.lanes <= lane_count && control.offset % sizeof(float) == 0U
                             && control.offset + control.lanes * sizeof(float) <= record.size();
        const auto stated = [&] {
            switch (field.kind) {
            case material_field_kind_image:
                return field.image != nullptr;
            case material_field_kind_noise:
                return field.scale > 0.0F && field.octaves > 0U;
            case material_field_kind_property:
                return library.lanes(field.property) > 0U;
            case material_field_kind_cavity:
            case material_field_kind_curvature:
                return field.radius > 0.0F;
            }
            return false;
        };
        return !aligned || !stated() || field.lane > (field.kind == material_field_kind_image ? std::uint32_t{material_field_lane_luminance} : lane_count - 1U);
    };
    const auto limits = [&] -> std::expected<void, Failure> {
        const auto found = graphics::materials::broken(*stage, record, varying);
        return found ? refused(std::format("{} leaves its limits {} to {} or varies as another type", found->path, found->least, found->most)) : std::expected<void, Failure>{};
    };
    return !stage                                           ? failure(Cause::missing, std::string{node.stage} + " is in no opened listing")
           : node.before > index || node.second > index     ? refused("reads a surface formed after it")
           : stage->size != record.size()                   ? refused("the record holds " + std::to_string(record.size()) + " bytes and the shader reads " + std::to_string(stage->size))
           : (stage->surfaces == 2U) != (node.second != 0U) ? refused(stage->surfaces == 2U ? "takes a second surface" : "takes one surface")
           : varying.size() > material_most_controls        ? refused("varies more controls than one stage can")
           : std::ranges::any_of(varying, incomplete)       ? refused("a varying control lies outside the record or its field is incomplete")
                                                            : limits();
}

auto worked(const material_program& program, const material_bake& bake, float footprint, std::function<std::expected<void, Failure>(const Pass&)> send) -> std::expected<void, Failure> {
    return valid(program, bake, footprint).and_then([&] {
        return Baking{.work = {.library = program.library, .send = std::move(send)}, .program = program, .bake = bake, .footprint = footprint}.complete();
    });
}

auto baked(const material_program& program, const material_bake& bake, float footprint = 0.0F) -> std::expected<void, Failure> {
    Schedule schedule{*program.library.get().machine, program.library.get().queue, bake.pace};
    return worked(program, bake, footprint, [&](const Pass& pass) { return schedule.run(pass); }).and_then([&] { return schedule.finish(); });
}

auto dispatched(const Pass& pass, id<MTLComputePipelineState> state, id<MTLComputeCommandEncoder> encoder) -> std::expected<void, Failure> {
    const std::array origin{static_cast<std::uint32_t>(pass.origin.width), static_cast<std::uint32_t>(pass.origin.height), 0U};
    const auto width = state.threadExecutionWidth;
    [encoder setComputePipelineState:state];
    [encoder setBytes:origin.data() length:sizeof origin atIndex:grid_origin_slot];
    std::ranges::for_each(std::views::indices(pass.textures.size()), [&](std::size_t index) { [encoder setTexture:pass.textures[index] atIndex:index]; });
    std::ranges::for_each(pass.reached, [&](id<MTLAllocation> image) { [encoder useResource:static_cast<id<MTLResource>>(image) usage:MTLResourceUsageRead]; });
    return each(pass.arguments, [&](const Argument& argument) {
        const auto bound = [&](id<MTLBuffer> held) { [encoder setBuffer:held offset:0U atIndex:argument.slot]; };
        return argument.value
            .visit<std::expected<id<MTLBuffer>, Failure>>(Overloaded{
                [](const Range& range) static { return range.buffer; },
                [&](const std::vector<std::byte>& inlined) { return buffer(encoder.device, inlined); },
                [](id<MTLAccelerationStructure>) static { return failure(Cause::invalid, "a bake traces no rays"); }
            })
            .transform(bound);
    }).transform([&] { [encoder dispatchThreads:pass.grid threadsPerThreadgroup:pass.group.value_or(MTLSizeMake(width, state.maxTotalThreadsPerThreadgroup / width, 1U))]; });
}

auto encoded(const material_program& program, const material_bake& bake, id<MTLComputeCommandEncoder> encoder) -> std::expected<void, Failure> {
    auto& pipelines = program.library.get().machine->pipelines();
    std::vector<Pass> passes{};
    const auto gathered = [&](const Pass& pass) -> std::expected<void, Failure> {
        passes.push_back(pass);
        return {};
    };
    const auto sent = [&] -> std::expected<void, Failure> {
        const auto costs = passes | std::views::transform([&](const Pass& pass) {
            const auto known = pipelines.known(pass.kernel);
            const auto cost = known ? known->cost : Cost{};
            return Cost{.seconds = cost.seconds * pass.weight * static_cast<double>(pass.grid.width * pass.grid.height), .measured = cost.measured};
        }) | std::ranges::to<std::vector>();
        const auto seconds = std::ranges::fold_left(costs | std::views::transform(&Cost::seconds), 0.0, std::plus{});
        const auto allowed = static_cast<double>(bake.pace.command > 0.0F ? bake.pace.command : scheduling_pace_shared.command);
        const auto texels = static_cast<double>(bake.domain.width) * static_cast<double>(bake.domain.height);
        return std::ranges::contains(costs, 0.0, &Cost::measured) ? failure(Cause::invalid, "no bake has timed every pass of this material yet")
               : seconds > allowed
                   ? failure(Cause::invalid, std::format("one command holds {:.0f} texels of this material and the domain {:.0f}", std::floor(texels * allowed / seconds), texels))
                   : each(passes, [&](const Pass& pass) { return pipelines.find(pass.kernel).and_then([&](const Pipeline& pipeline) { return dispatched(pass, pipeline.state, encoder); }); });
    };
    return worked(program, bake, 0.0F, gathered).and_then(sent);
}

}

auto graphics::materials::library_of(const material_program& program) -> material_library& { return program.library; }

// --- [ENTRY_POINTS] --------------------------------------------------------------------

auto material_interface_digest() noexcept -> uint64_t { return material_shaders_interface_digest; }

auto material_error_message_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto material_error_place_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->place.c_str() : ""; }

auto material_error_destroy(const material_error* _Nullable error) noexcept -> void { std::default_delete<const material_error>{}(error); }

auto material_library_open(uint64_t interface_digest,
    void* device,
    const material_shaders* shaders,
    size_t count,
    const char* _Nullable archives,
    material_library* _Nullable* _Nonnull library,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto gpu = (__bridge id<MTLDevice>)device;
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

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

auto material_program_create(material_library* library, const material_graph* graph, material_program* _Nullable* _Nonnull program, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto nodes = viewed(graph->nodes, graph->count);
        const auto checked = each(std::views::indices(nodes.size()), [&](std::size_t index) { return within(*library, nodes[index], index); });
        return graph->formed > nodes.size()
                   ? failure(Cause::invalid, "relief reads a node the material does not hold")
                   : checked
                         .and_then([&] {
                             return library->machine->pipelines().prepare(nodes | std::views::transform([](const material_node& node) static {
                                 return Kernel{.name = kernel_of(node.stage, node.varying_count > 0U)};
                             }) | std::ranges::to<std::vector>());
                         })
                         .transform([&] {
                             *program = std::make_unique<material_program>(
                                 *library, nodes | std::views::transform(graphics::materials::kept) | std::ranges::to<std::vector>(), graph->formed > 0U ? graph->formed : nodes.size())
                                            .release();
                         });
    }));
}

auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->surfaces.graph; }

auto material_program_bake(material_program* program, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] { return baked(*program, *bake); }));
}

auto material_program_encode(material_program* program, void* encoder, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] { return encoded(*program, *bake, (__bridge id<MTLComputeCommandEncoder>)encoder); }));
}

auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto width = std::max(1UZ, static_cast<std::size_t>(std::ceil(std::sqrt(static_cast<double>(count)))));
        const auto height = (count + width - 1U) / width;
        const auto image = [&] { return texture(program->library.get().device(), {.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(width, height, 1U)}, MTLResourceStorageModeShared); };
        const auto measured = [&](id<MTLTexture> positions, id<MTLTexture> output) {
            std::vector<simd_float4> held(width * height);
            const auto whole = MTLRegionMake2D(0U, 0U, width, height);
            const auto row = width * sizeof(simd_float4);
            std::ranges::transform(viewed(points, count), held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
            [positions replaceRegion:whole mipmapLevel:0U withBytes:held.data() bytesPerRow:row];
            const material_plane plane{.texture = (__bridge void*)output, .property = property};
            const material_bake bake{
                .domain =
                    {.positions = (__bridge void*)positions,
                        .width = static_cast<std::uint32_t>(width),
                        .height = static_cast<std::uint32_t>(height),
                        .across = metal_wrap_mode_code_clamp,
                        .down = metal_wrap_mode_code_clamp},
                .planes = &plane,
                .plane_count = 1U,
            };
            return baked(*program, bake, footprint).transform([&] {
                [output getBytes:held.data() bytesPerRow:row fromRegion:whole mipmapLevel:0U];
                void* const target = values;
#pragma clang unsafe_buffer_usage begin
                std::ranges::copy(std::as_bytes(std::span{held}.first(count)), static_cast<std::byte*>(target));
#pragma clang unsafe_buffer_usage end
            });
        };
        return count == 0U           ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) ? failure(Cause::invalid, "a sample states the width it covers in meters")
                                     : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }
