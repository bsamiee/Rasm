#include "graphics/materials/materials.h"

#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <simd/geometry.h>

#include <bit>
#include <cmath>
#include <cstddef>
#include <limits>
#include <numbers>
#include <string_view>

#include "graphics/imaging/relief/conversion.h"
#include "graphics/imaging/relief/exposure.h"
#include "graphics/imaging/relief/profiles.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/transport.h"
#include "graphics/imaging/relief/weathering.h"
#include "graphics/materials/interface_digest.h"
#include "graphics/materials/library.hpp"
#include "graphics/materials/preview.h"
#include "graphics/materials/weathering/exposure.h"
#include "graphics/scheduling/transients.hpp"

using graphics::materials::answered;
using graphics::materials::Baked_maps;
using graphics::materials::borrowed;
using graphics::materials::independent;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::pixel_type;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::contain;
using graphics::scheduling::each;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Kernel;
using graphics::scheduling::Pass;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Schedule;
using graphics::scheduling::Storing;
using graphics::scheduling::target_of;
using graphics::scheduling::texture;
using graphics::scheduling::Timing;
using graphics::scheduling::viewed;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto largest_tile = 256U;
constexpr auto state_memory_fraction = 1.0 / 16.0;
constexpr auto coarsest_side = 64U;
constexpr auto seam_clearance = 3U;
constexpr auto exposure_radius_fraction = 1.0F / 16.0F;
constexpr auto texels_per_region = 16UZ;
constexpr std::string_view weathering_stage = "material_weathering";
constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};

constexpr std::array derived_rows{
    std::pair{material_property_color, material_stored_rows(material_property_base, material_property_conductor, material_property_conductor_weight, material_property_opacity)},
    std::pair{material_property_normal, material_stored_rows(material_property_slope)},
    std::pair{material_property_coat_normal, material_stored_rows(material_property_coat_slope)},
    std::pair{material_property_resolved_roughness, material_stored_rows(material_property_roughness, material_property_slope_variance)},
    std::pair{material_property_coat_resolved_roughness, material_stored_rows(material_property_coat_roughness, material_property_coat_slope_variance)},
    std::pair{material_property_direction, material_stored_rows(material_property_anisotropy)}
};

}

// --- [TYPES] ---------------------------------------------------------------------------

struct material_program {
    material_program(const Library& held, std::vector<Node> nodes, std::size_t formed, id _Nullable owner)
        : library{held.shared_from_this()}, backing{owner}, surfaces{std::move(nodes), formed} {}

    std::shared_ptr<const Library> library;
    id _Nullable backing;
    graphics::materials::Graph surfaces;
    std::vector<std::shared_ptr<Timing>> timings{surfaces.nodes | std::views::transform([](const Node&) static { return std::make_shared<Timing>(); }) | std::ranges::to<std::vector>()};
    std::vector<id<MTLTexture>> images{surfaces.nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform([](const material_varying& control) static {
        return filled(borrowed(control.field.image));
    }) | std::views::join | std::ranges::to<std::vector>()};
    std::vector<std::size_t> slots{[this] {
        const auto count = surfaces.nodes.size();
        auto last = std::views::indices(count + 1U) | std::ranges::to<std::vector>();
        std::ranges::for_each(std::views::enumerate(surfaces.nodes), [&](const auto& stage) {
            const auto& [index, node] = stage;
            const auto use = static_cast<std::size_t>(index) + 1U;
            last[node.before] = use;
            last[node.second] = node.second != 0U ? use : last[node.second];
        });
        std::vector<std::size_t> used{};
        std::vector<std::size_t> planned{};
        planned.reserve(last.size());
        std::ranges::for_each(std::views::enumerate(last), [&](const auto& life) {
            const auto& [index, until] = life;
            const auto free = std::ranges::find_if(used, [&](std::size_t end) { return end < static_cast<std::size_t>(index); });
            planned.push_back(static_cast<std::size_t>(free - used.begin()));
            auto& slot = free != used.end() ? *free : used.emplace_back();
            slot = until;
        });
        return planned;
    }()};

    auto fields(auto... kinds) const {
        return surfaces.nodes | std::views::transform(&Node::varying) | std::views::join | std::views::transform(&material_varying::field) | std::views::filter([=](const material_field& field) {
            return (... || (field.kind == kinds));
        });
    }
};

namespace {

struct Tile {
    metal_grid_origin first;
    std::uint32_t width;
    std::uint32_t height;
};

struct Exposure_maps {
    id<MTLTexture> _Nullable sky;
    id<MTLTexture> _Nullable curvature;
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
    id<MTLTexture> _Nullable regions;
    id<MTLTexture> _Nullable heights;
    id<MTLTexture> _Nullable washed;
    float finest;
    std::uint32_t lane;
};

struct Erosion_maps {
    id<MTLTexture> _Nullable ground;
    id<MTLTexture> _Nullable runoff;
};

struct Placement_maps {
    id<MTLTexture> _Nullable relief{};
    id<MTLTexture> _Nullable distances{};
    id<MTLTexture> _Nullable units{};
    id<MTLTexture> _Nullable cuts{};
    id<MTLTexture> _Nullable lifts{};
};

struct Region_labels {
    id<MTLTexture> labels;
    id<MTLBuffer> pieces;
    id<MTLBuffer> regions;
};

struct Tile_seam {
    id<MTLBuffer> _Nullable path{};
    metal_grid_origin extent{};
};

struct Relief_field_map {
    material_field_kind kind;
    float radius;
    id<MTLTexture> texture;
};

struct Relief_survey {
    std::size_t source;
    bool external{};
    std::optional<material_weathering> exposure{};
    std::vector<material_field> fields{};
    std::vector<Relief_field_map> derived{};
    std::optional<Exposure_maps> around{};
};

struct Stage_surveys {
    std::optional<std::size_t> input{};
    std::optional<std::size_t> output{};
    std::optional<std::size_t> fields{};
};

struct Stage_buffers {
    id<MTLBuffer> record;
    id<MTLBuffer> _Nullable controls{};
    const Relief_field_map* _Nullable fields{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KERNELS]

auto stage_kernel(const std::string& stage, bool varied) -> Kernel { return {.name = stage, .constants = {{.index = 0U, .value = static_cast<std::uint32_t>(varied), .type = MTLDataTypeBool}}}; }

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string {
    const auto type = pixel_type(format);
    return type == MTLDataTypeUInt ? name + "_counts" : type == MTLDataTypeInt ? name + "_integer" : name;
}

constexpr auto property_rows(material_property property) -> std::uint32_t {
    const auto* const found = std::ranges::find(derived_rows, property, &std::pair<material_property, std::uint32_t>::first);
    return found != derived_rows.end() ? found->second : material_stored_rows(property);
}

auto tiles_over(std::uint32_t side, std::uint32_t width, std::uint32_t height) {
    const auto columns = (width + side - 1U) / side;
    return std::views::indices(columns * ((height + side - 1U) / side)) | std::views::transform([=](std::uint32_t index) {
        const metal_grid_origin first{.x = index % columns * side, .y = index / columns * side};
        return Tile{.first = first, .width = std::min(side, width - first.x), .height = std::min(side, height - first.y)};
    });
}

auto output_size(id<MTLTexture> _Nullable rows, std::span<const material_plane> planes) -> MTLSize {
    const auto target = rows != nil || planes.empty() ? rows : borrowed(planes.front().texture);
    return MTLSizeMake(target.width, target.height, 1U);
}

// --- [BAKING]

struct Bake_encoder {
    std::function<std::expected<void, Failure>(const Pass&)> send;
    std::reference_wrapper<const material_program> program;
    material_bake bake;
    Relief_domain domain{.texel_size = bake.domain.placement.texel, .across = bake.domain.across, .down = bake.domain.down};
    Storing storing{.device = program.get().library->device()};
    std::size_t state_size{program.get().library->state_size};
    std::size_t share_size{program.get().library->share_size};
    std::size_t value_size{std::ranges::fold_left(
        program.get().surfaces.nodes, 0UZ, [](std::size_t held, const Node& node) static { return std::max(held, varying_words(node.varying) * sizeof(std::uint32_t)); })};
    std::uint32_t side{[this] {
        const auto copies = bake.domain.overlap > 0.0F ? 4U : 1U;
        const auto live = std::ranges::max(program.get().slots) + 1U;
        const auto exposure = std::ranges::contains(program.get().surfaces.nodes, weathering_stage, &Node::stage) ? state_size : 0U;
        const auto per_texel = std::max(copies * live * state_size + exposure + value_size + share_size, 1UZ);
        const auto budget = std::min(state_memory_fraction * static_cast<double>(graphics::materials::available(storing.device)), static_cast<double>(storing.device.maxBufferLength));
        const auto available = std::sqrt(budget / static_cast<double>(per_texel));
        const auto requested = std::max(bake.reduction, std::bit_ceil(std::min(largest_tile, std::max(bake.domain.width, bake.domain.height))));
        const auto permitted = static_cast<std::uint32_t>(std::clamp(available, 1.0, static_cast<double>(requested)));
        return std::min(permitted, std::max(bake.reduction, std::bit_floor(permitted)));
    }()};
    float footprint{};
    std::size_t tile_texels{std::size_t{side} * side};
    std::vector<Stage_buffers> stage_buffers{
        program.get().surfaces.nodes | std::views::transform([this](const Node& node) { return Stage_buffers{.record = storing.copy(node.record)}; }) | std::ranges::to<std::vector>()
    };
    std::vector<Relief_survey> relief_surveys{};
    std::vector<Stage_surveys> stage_surveys{program.get().surfaces.nodes.size() + 1U};
    std::map<std::size_t, std::vector<std::size_t>> branches{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch{};
    std::array<Tile_seam, 2U> cuts{};
    Placement_maps placement_maps{};
    material_given given{bake.environment.given};
    material_passes passes{bake.environment.passes};
    MTLSize raster{MTLSizeMake(bake.domain.width, bake.domain.height, 1U)};
    float feather{std::max(1.0F,
        std::min(bake.domain.feather / bake.domain.placement.texel,
            0.5F * (static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bake.domain.width / 2U, bake.domain.height / 2U})) - float{seam_clearance})))};

    // --- [PASSES]

    auto enqueue(const Pass& pass) -> void {
        storing.outcome = storing.outcome.and_then([&] { return send(pass); });
    }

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

    static auto pass(Kernel kernel, const Tile& tile, std::vector<id<MTLTexture> _Nullable> textures, const std::map<std::size_t, id<MTLBuffer> _Nullable>& buffers, const Material_region& constants)
        -> Pass {
        std::vector<Argument> arguments{{.slot = 2U, .value = bytes(constants)}};
        std::ranges::for_each(
            buffers, [&](const auto& bound) { arguments.insert(arguments.end(), bound.second != nil ? 1U : 0U, Argument{.slot = bound.first, .value = Range{.buffer = bound.second}}); });
        return {
            .kernel = std::move(kernel),
            .grid = MTLSizeMake(tile.width, tile.height, 1U),
            .origin = MTLSizeMake(tile.first.x, tile.first.y, 0U),
            .textures = std::move(textures),
            .arguments = std::move(arguments),
        };
    }

    auto dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<Argument> arguments, double weight = 1.0) -> void {
        arguments.insert(arguments.end(), std::ranges::contains(arguments, 1U, &Argument::slot) ? 0U : 1U, Argument{.slot = 1U, .value = bytes(domain)});
        enqueue({.kernel = {.name = std::move(kernel)}, .grid = grid, .textures = std::move(textures), .arguments = std::move(arguments), .weight = weight});
    }

    auto dispatch_relief(std::string kernel, std::vector<id<MTLTexture> _Nullable> textures, const auto&... settings) -> id<MTLTexture> {
        const id<MTLTexture> output = textures.front();
        std::vector<Argument> arguments{};
        (arguments.push_back({.slot = arguments.size(), .value = bytes(settings)}), ...);
        dispatch(std::move(kernel), MTLSizeMake(output.width, output.height, 1U), std::move(textures), std::move(arguments));
        return output;
    }

    auto scratch_buffer(const std::string& name, std::size_t size) -> id<MTLBuffer> {
        const auto found = scratch.find(name);
        return found != scratch.end() ? found->second : scratch.emplace(name, storing.room<std::byte>(size)).first->second;
    }

    auto image(MTLPixelFormat format, std::size_t width, std::size_t height) -> id<MTLTexture> { return storing.image({.format = format, .extent = MTLSizeMake(width, height, 1U)}); }

    // --- [STAGES]

    auto upstream_stages(std::size_t count) -> const std::vector<std::size_t>& {
        const auto found = branches.find(count);
        const auto traced = [&] -> const std::vector<std::size_t>& {
            std::vector<bool> used(count + 1U);
            used[count] = true;
            const auto stages = std::views::indices(count);
            std::ranges::for_each(stages | std::views::reverse, [&](std::size_t index) {
                const auto& node = program.get().surfaces.nodes[index];
                used[node.before] = used[node.before] || used[index + 1U];
                used[node.second] = used[node.second] || used[index + 1U];
            });
            auto active = stages | std::views::filter([&](std::size_t index) { return used[index + 1U]; });
            return branches.emplace(count, active | std::ranges::to<std::vector>()).first->second;
        };
        return found != branches.end() ? found->second : traced();
    }

    static auto resolve_control(material_varying control, std::vector<id<MTLAllocation>>& reached, std::span<const Relief_field_map> derived) -> material_varying {
        auto& field = control.field;
        const bool sheltered = field.kind == material_field_kind_cavity;
        const auto found = std::ranges::find_if(derived, [&](const Relief_field_map& held) { return held.kind == field.kind && std::is_eq(held.radius <=> field.radius); });
        const id<MTLTexture> texture = found != derived.end() ? found->texture : borrowed(field.image);
        reached.insert(reached.end(), texture != nil ? 1U : 0U, texture);
        const bool unstated = std::is_eq(field.least <=> field.most);
        const std::pair ends{unstated ? 0.0F : field.least, unstated ? 1.0F : field.most};
        field.image = texture != nil ? std::bit_cast<void*>(texture.gpuResourceID) : nullptr;
        field.least = sheltered ? 1.0F - ends.first : ends.first;
        field.most = sheltered ? 1.0F - ends.second : ends.second;
        field.scale = sheltered || field.kind == material_field_kind_curvature ? 0.0F : field.scale;
        field.lane = sheltered ? 3U : field.lane;
        return control;
    }

    static auto varying_words(std::span<const material_varying> controls) -> std::size_t {
        return std::ranges::fold_left(controls, 0UZ, [](std::size_t held, const material_varying& control) static { return held + control.lanes; });
    }

    auto encode_stage(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after, std::span<const Relief_field_map> derived) -> void {
        const auto& node = program.get().surfaces.nodes[index];
        auto settings = region(tile);
        settings.words = static_cast<std::uint32_t>(varying_words(node.varying));
        settings.controls = static_cast<std::uint32_t>(node.varying.size());
        const id<MTLBuffer> values = settings.words > 0U ? scratch_buffer("values", value_size * tile_texels) : nil;
        const id<MTLBuffer> shares = settings.words > 0U ? scratch_buffer("shares", share_size * tile_texels) : nil;
        auto own = settings;
        std::vector<material_varying> controls{};
        controls.reserve(node.varying.size());
        std::ranges::for_each(node.varying, [&](const material_varying& control) {
            own.led = control.offset == 0U ? 1U : 0U;
            auto varying = pass({.name = "material_varied"}, tile, {}, {{3U, before}, {5U, values}, {6U, shares}}, own);
            const auto& bound = controls.emplace_back(resolve_control(control, varying.reached, derived));
            varying.arguments.push_back({.slot = 4U, .value = bytes(bound)});
            enqueue(varying);
            own.word += control.lanes;
        });
        settings.led = std::ranges::contains(controls, 0U, &material_varying::offset) ? 1U : 0U;
        auto& stage = stage_buffers[index];
        const bool reuse = stage.controls != nil && stage.fields == derived.data();
        stage.controls = controls.empty() || reuse ? stage.controls : storing.copy(controls);
        stage.fields = derived.data();
        auto operation =
            pass(stage_kernel(node.stage, !controls.empty()), tile, {}, {{0U, stage.record}, {1U, stage.controls}, {3U, before}, {4U, after}, {5U, second}, {6U, shares}, {7U, values}}, settings);
        operation.timing = program.get().timings[index];
        enqueue(operation);
    }

    auto encode_stages(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer> {
        const auto mesh = borrowed(given.mesh);
        const auto state = [&](std::size_t surface) {
            return scratch_buffer("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(program.get().slots[surface]), state_size * tile_texels);
        };
        auto placement = region(tile, continued);
        placement.cut = {.x = cuts[0].extent.x, .y = cuts[1].extent.x};
        enqueue(pass({.name = "material_placed"},
            tile,
            {borrowed(bake.domain.positions), borrowed(bake.domain.charts), placement_maps.relief, placement_maps.distances, placement_maps.units, placement_maps.cuts, placement_maps.lifts, mesh},
            {{4U, state(0U)}},
            placement));
        const auto around = [&](std::size_t survey) -> const std::optional<Exposure_maps>& { return relief_surveys[survey].around; };
        const auto surround = [&](const Exposure_maps& held, id<MTLBuffer> _Nullable before, id<MTLBuffer> after) {
            auto settings = region(tile);
            settings.finest = held.finest;
            settings.lane = held.lane;
            enqueue(pass(
                {.name = "material_surrounded"}, tile, {held.sky, held.curvature, held.ground, held.runoff, held.regions, held.heights, held.washed, mesh}, {{3U, before}, {4U, after}}, settings));
        };
        const auto apply = [&](std::size_t surface) { std::ranges::for_each(stage_surveys[surface].output.and_then(around), [&](const Exposure_maps& held) { surround(held, nil, state(surface)); }); };
        apply(0U);
        std::ranges::for_each(upstream_stages(count), [&](std::size_t index) {
            const auto& node = program.get().surfaces.nodes[index];
            const auto& site = stage_surveys[index + 1U];
            const auto input = site.input.and_then(around);
            const auto scoped = [&] {
                const id<MTLBuffer> buffer = scratch_buffer("exposure input", state_size * tile_texels);
                surround(*input, state(node.before), buffer);
                return buffer;
            };
            const auto derived = site.fields.transform([&](std::size_t survey) { return std::span<const Relief_field_map>{relief_surveys[survey].derived}; });
            encode_stage(tile, index, input ? scoped() : state(node.before), node.second != 0U ? state(node.second) : nil, state(index + 1U), derived.value_or(std::span<const Relief_field_map>{}));
            apply(index + 1U);
        });
        return state(count);
    }

    // --- [TILES]

    auto blend_seam(const Tile& tile, std::uint32_t axis, std::uint32_t row, const auto& form) -> id<MTLBuffer> {
        const id<MTLBuffer> own = form(tile, 0U);
        const auto& seam = cuts[axis];
        const auto first = axis == 0U ? tile.first.x : tile.first.y;
        const auto end = first + (axis == 0U ? tile.width : tile.height);
        const auto length = axis == 0U ? bake.domain.width : bake.domain.height;
        const auto tail = length - static_cast<std::uint32_t>(std::ceil(0.5F * (feather - 1.0F)));
        const std::array edges{std::pair{first, std::min(end, seam.extent.x)}, std::pair{std::max(first, tail), end}};
        const auto overlaps = [&](const auto& edge) { return seam.path != nil && edge.first < edge.second; };
        std::ranges::for_each(edges | std::views::filter(overlaps), [&](const auto& edge) {
            const auto [begin, past] = edge;
            const Tile strip = axis == 0U ? Tile{.first = {.x = begin, .y = tile.first.y}, .width = past - begin, .height = tile.height}
                                          : Tile{.first = {.x = tile.first.x, .y = begin}, .width = tile.width, .height = past - begin};
            auto settings = region(strip, {.x = 0U, .y = row});
            settings.axis = axis;
            settings.cut = seam.extent;
            auto blend = pass({.name = "material_closed"}, strip, {}, {{0U, seam.path}, {5U, form(strip, 1U)}}, settings);
            const auto offset = (strip.first.y - tile.first.y) * side + strip.first.x - tile.first.x;
            blend.arguments.push_back({.slot = 4U, .value = Range{.buffer = own, .offset = offset * state_size}});
            enqueue(blend);
        });
        return own;
    }

    auto blend_horizontal_seam(const Tile& tile, std::uint32_t row, std::size_t count) -> id<MTLBuffer> {
        return blend_seam(tile, 0U, row, [&](const Tile& strip, std::uint32_t column) { return encode_stages(strip, {.x = column, .y = row}, count); });
    }

    auto bake_tile(const Tile& tile, std::size_t count) -> id<MTLBuffer> {
        return blend_seam(tile, 1U, 0U, [&](const Tile& strip, std::uint32_t row) { return blend_horizontal_seam(strip, row, count); });
    }

    auto find_seam(std::uint32_t axis, metal_grid_origin extent) -> void {
        const auto count = std::size_t{extent.x} * extent.y;
        const id<MTLBuffer> costs = storing.room<float>(count);
        const id<MTLBuffer> moves = storing.room<std::byte>(count);
        const id<MTLBuffer> path = storing.room<float>(extent.y);
        auto settings = region({});
        settings.axis = axis;
        settings.cut = extent;
        settings.margin = static_cast<std::uint32_t>(std::ceil(feather));
        std::ranges::for_each(axis == 0U ? tiles_over(side, extent.x, extent.y) : tiles_over(side, extent.y, extent.x), [&](const Tile& tile) {
            const auto every = program.get().surfaces.nodes.size();
            const id<MTLBuffer> own = blend_horizontal_seam(tile, 0U, every);
            const id<MTLBuffer> continuation = axis == 0U ? encode_stages(tile, {.x = 1U}, every) : blend_horizontal_seam(tile, 1U, every);
            auto placed = settings;
            placed.first = tile.first;
            enqueue(pass({.name = "material_difference"}, tile, {}, {{3U, own}, {4U, continuation}, {5U, costs}}, placed));
        });
        const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
            std::ranges::for_each(std::views::indices((extent.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
                auto window = settings;
                window.first.y = step * material_cut_rows;
                window.extent.y = std::min<std::uint32_t>(material_cut_rows, extent.y - window.first.y);
                auto traced = pass({.name = kernel}, {.width = threads, .height = 1U}, {}, {{0U, path}, {3U, held}, {4U, moves}, {5U, costs}}, window);
                traced.group = MTLSizeMake(threads, 1U, 1U);
                traced.partition = graphics::scheduling::Collective{};
                enqueue(traced);
            });
        };
        stepped("material_cut", extent.x, storing.room<float>(2UZ * extent.x));
        stepped("material_cut_traced", 1U, storing.room<std::uint32_t>(1U));
        cuts[axis] = {.path = path, .extent = extent};
    }

    auto find_seams() -> void {
        const auto narrowest = 2U * static_cast<std::uint32_t>(std::ceil(feather)) + seam_clearance;
        const auto columns = [&](metal_wrap_mode_code wrap, std::uint32_t length) {
            const auto most = std::min<std::uint32_t>(material_cut_columns, length / 2U);
            const auto wanted = bake.domain.overlap / bake.domain.placement.texel;
            const bool closes = wrap == metal_wrap_mode_code_periodic && wanted > 0.0F && bake.domain.positions == nullptr && most >= narrowest;
            return closes ? std::max(narrowest, static_cast<std::uint32_t>(std::min(wanted, static_cast<float>(most)))) : 0U;
        };
        const auto height = columns(bake.domain.down, bake.domain.height);
        const std::array wanted{metal_grid_origin{.x = columns(bake.domain.across, bake.domain.width), .y = bake.domain.height + height}, metal_grid_origin{.x = height, .y = bake.domain.width}};
        std::ranges::for_each(std::views::indices(std::uint32_t{wanted.size()}) | std::views::filter([&](std::uint32_t axis) { return wanted[axis].x > 0U; }),
            [&](std::uint32_t axis) { find_seam(axis, wanted[axis]); });
    }

    // --- [RELIEF]

    auto write_planes(std::span<const material_plane> planes, std::size_t count, id<MTLTexture> _Nullable whole, metal_grid_origin first = {}, std::uint32_t reduction = 1U) -> void {
        const auto wanted = std::ranges::fold_left(planes, 0U, [](std::uint32_t held, const material_plane& plane) static { return held | property_rows(plane.property); });
        const auto target = output_size(whole, planes);
        const auto step = side / reduction;
        const auto extent = MTLSizeMake(std::min<NSUInteger>(step, target.width), std::min<NSUInteger>(step, target.height), 1U);
        const id<MTLTexture> rows = wanted != 0U ? storing.image({.format = MTLPixelFormatRGBA32Float, .extent = extent, .slices = static_cast<std::size_t>(std::popcount(wanted))}) : nil;
        std::ranges::for_each(tiles_over(step, static_cast<std::uint32_t>(target.width), static_cast<std::uint32_t>(target.height)), [&](const Tile& tile) {
            const Tile source{.first = {.x = first.x + tile.first.x * reduction, .y = first.y + tile.first.y * reduction}, .width = tile.width * reduction, .height = tile.height * reduction};
            const id<MTLBuffer> state = bake_tile(source, count);
            std::ranges::for_each(filled(whole), [&](id<MTLTexture> held) { write_rows(tile, state, held, bake.row_mask, true, source.first, reduction); });
            std::ranges::for_each(filled(rows), [&](id<MTLTexture> held) { write_rows(tile, state, held, wanted, false, source.first, reduction); });
            std::ranges::for_each(planes, [&](const material_plane& plane) { export_plane(tile, plane, rows, wanted); });
        });
    }

    auto integrate_normals(id<MTLTexture> normals) -> id<MTLTexture> {
        std::vector rises{dispatch_relief("relief_rises", {image(MTLPixelFormatRG32Float, raster.width, raster.height), normals})};
        std::ranges::for_each(std::views::indices(std::bit_width(std::max(raster.width, raster.height) - 1U)), [&](auto) {
            const id<MTLTexture> finer = rises.back();
            rises.push_back(dispatch_relief("relief_rises_reduced", {image(MTLPixelFormatRG32Float, (finer.width + 1U) / 2U, (finer.height + 1U) / 2U), finer}));
        });
        const auto solved = std::ranges::fold_left(rises | std::views::reverse, id<MTLTexture>{nil}, [&](id<MTLTexture> _Nullable coarse, id<MTLTexture> rise) {
            return dispatch_relief("relief_heights", {image(MTLPixelFormatR32Float, rise.width, rise.height), rise, coarse});
        });
        const auto settings = passes.relaxation != nullptr ? *passes.relaxation : usual_relaxation;
        return std::ranges::fold_left(std::views::indices(settings.passes), solved, [&](id<MTLTexture> held, auto) {
            return dispatch_relief("relief_relaxation", {image(MTLPixelFormatR32Float, raster.width, raster.height), rises.front(), held}, settings);
        });
    }

    auto measure_sky(id<MTLTexture> relief, Relief_exposure search) -> id<MTLTexture> {
        const auto mesh = borrowed(given.mesh);
        const auto reach = exposure_radius_fraction * std::min(domain.texel_size.x * static_cast<float>(raster.width), domain.texel_size.y * static_cast<float>(raster.height));
        search.radius = search.radius > 0.0F ? search.radius : reach;
        search.slices = search.slices > 0U ? search.slices : relief_directions;
        search.steps = search.steps > 0U ? std::max(2U, search.steps) : relief_directions;
        const auto distance = std::min(static_cast<double>(relief_side), static_cast<double>(search.radius) / static_cast<double>(simd_reduce_min(domain.texel_size)));
        const auto spacing = std::log2(std::max(1.0, distance)) / (search.steps - 1U);
        const auto refinements = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(1.0, distance * spacing * std::numbers::ln2))));
        const auto samples = distance < 1.0 ? 0.0 : search.steps + 2.0 * refinements;
        const auto sky = image(MTLPixelFormatRGBA16Float, relief.width, relief.height);
        dispatch(mesh != nil ? "material_sky" : "relief_exposure",
            MTLSizeMake(relief.width, relief.height, 1U),
            {sky, relief, mesh},
            {{.slot = 0U, .value = bytes(search)}},
            search.slices * (1.0 + 2.0 * samples));
        return sky;
    }

    auto measure_curvature(id<MTLTexture> relief, float radius) -> id<MTLTexture> {
        const auto mesh = borrowed(given.mesh);
        return dispatch_relief(
            mesh != nil ? "material_curvature" : "relief_curvature", {image(MTLPixelFormatRGBA32Float, relief.width, relief.height), relief, mesh}, Relief_curvature{.radius = radius});
    }

    // --- [REGIONS]

    auto label_regions(id<MTLTexture> values, Region_rule rule) -> Region_labels {
        const auto texels = raster.width * raster.height;
        rule.step = rule.step > 0.0F ? rule.step : INFINITY;
        rule.capacity = 1U + static_cast<std::uint32_t>(std::min(texels, rule.capacity > 0U ? std::size_t{rule.capacity} : texels / texels_per_region + 1U));
        const auto lines = std::max(raster.width, raster.height);
        const Region_labels made{
            .labels = storing.image({.format = MTLPixelFormatR32Uint, .extent = raster, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageShaderAtomic}),
            .pieces = storing.room<Region_piece>(rule.capacity),
            .regions = storing.room<Region>(rule.capacity)
        };
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = bytes(rule)},
            {.slot = 2U, .value = Range{.buffer = storing.room<Region_tally>(raster.height + 1U)}},
            {.slot = 3U, .value = Range{.buffer = made.pieces}},
            {.slot = 4U, .value = Range{.buffer = storing.room<Region_link>(lines * region_seam_lines)}},
            {.slot = 5U, .value = Range{.buffer = made.regions}}
        };
        const auto rows = MTLSizeMake(raster.height, 1U, 1U);
        const auto entries = MTLSizeMake(rule.capacity, 1U, 1U);
        const std::array joined{std::pair{"region_joins", raster}, std::pair{"region_roots", rows}, std::pair{"region_offsets", MTLSizeMake(1U, 1U, 1U)}};
        const auto run = [&](const auto& step) { dispatch(step.first, step.second, {values, nil, made.labels}, arguments); };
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

    auto render_regions(const Region_labels& groups, const Region_stock& stock, id<MTLTexture> _Nullable cut_from, id<MTLTexture> _Nullable lifts) -> id<MTLTexture> {
        const id<MTLTexture> numbers = image(cut_from != nil ? MTLPixelFormatRG32Uint : MTLPixelFormatR32Uint, raster.width, raster.height);
        dispatch("region_frames",
            raster,
            {numbers, nil, groups.labels, cut_from, lifts},
            {{.slot = 0U, .value = bytes(stock)}, {.slot = 3U, .value = Range{.buffer = groups.pieces}}, {.slot = 5U, .value = Range{.buffer = groups.regions}}});
        return numbers;
    }

    auto map_outline(const material_outline& outline) -> Placement_maps {
        const auto level = outline.level > 0.0F ? outline.level : 0.5F;
        const auto texels = raster.width * raster.height;
        const id<MTLTexture> mask = borrowed(outline.mask);
        const id<MTLTexture> distances = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = bytes(Relief_boundary{.level = level, .channel = outline.channel})},
            {.slot = 2U, .value = Range{.buffer = storing.room<std::uint16_t>(texels * 2U)}},
            {.slot = 3U, .value = Range{.buffer = storing.room<std::uint16_t>(texels * 8U)}},
            {.slot = 4U, .value = Range{.buffer = storing.room<std::uint32_t>(texels)}},
            {.slot = 5U, .value = Range{.buffer = storing.room<std::uint16_t>(texels)}}
        };
        std::ranges::for_each(
            std::array{
                std::pair{"boundary_edges", raster},
                std::pair{"boundary_rows", MTLSizeMake(raster.height, 2U, 1U)},
                std::pair{"boundary_columns", MTLSizeMake(raster.width, 2U, 1U)},
                std::pair{"boundary_distances", raster}
            },
            [&](const auto& step) { dispatch(step.first, step.second, {mask, distances}, arguments); });
        const auto groups = label_regions(mask, {.low = level, .high = INFINITY, .channel = outline.channel, .diagonal = outline.diagonal, .capacity = outline.capacity});
        const id<MTLTexture> cut_from = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        const id<MTLTexture> lifts = image(MTLPixelFormatRGBA32Float, raster.width, raster.height);
        return {.distances = distances, .units = render_regions(groups, outline.stock, cut_from, lifts), .cuts = cut_from, .lifts = lifts};
    }

    auto prepare_placement() -> void {
        placement_maps = passes.outline != nullptr ? map_outline(*passes.outline) : Placement_maps{};
        placement_maps.relief = given.relief != nullptr ? borrowed(given.relief) : given.normals != nullptr ? integrate_normals(borrowed(given.normals)) : nil;
    }

    // --- [WEATHER]

    auto erode(id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_weathering& stated) -> Erosion_maps {
        const auto mesh = borrowed(given.mesh);
        const id<MTLTexture> hardness = borrowed(given.hardness);
        const id<MTLTexture> supply = borrowed(given.supply);
        const auto openness = [&] {
            constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleBlue};
            return required(levels_of(mesh, 0U, 1U, channels), nil, "the mesh has no view of sky openness");
        };
        const id<MTLTexture> exposure = sky == nil && mesh != nil ? storing.kept(openness) : sky;
        const auto shorter = std::min(raster.width, raster.height);
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(1UZ, shorter / coarsest_side)));
        const auto texel = std::sqrt(domain.texel_size.x * domain.texel_size.y);
        const auto smoothed = std::min(levels - 1U, static_cast<std::size_t>(std::log2(std::max(1.0F, stated.scale / texel))));
        const bool windy = simd_length_squared(simd_make_float2(stated.wind.x, stated.wind.y)) > 0.0F;
        const auto sized = [&](MTLPixelFormat format, std::size_t level) { return image(format, std::max(1UZ, raster.width >> level), std::max(1UZ, raster.height >> level)); };
        const auto spread = [&](std::size_t level) { return Relief_domain{.texel_size = domain.texel_size * static_cast<float>(1U << level), .across = domain.across, .down = domain.down}; };
        const id<MTLTexture> runoff = sized(MTLPixelFormatRG16Float, smoothed);
        const auto settled = [&](id<MTLTexture> _Nullable coarse, std::size_t level) {
            const auto steps = stated.steps > 0U ? std::size_t{stated.steps} : std::max(1UZ, (shorter >> level) / 16U);
            const std::array grounds{sized(MTLPixelFormatRGBA32Float, level), sized(MTLPixelFormatRGBA32Float, level)};
            const id<MTLTexture> shares = sized(MTLPixelFormatRGBA16Float, level);
            const auto over = spread(level);
            const id<MTLTexture> winds =
                windy ? dispatch_relief("weathering_wind", {sized(MTLPixelFormatR16Float, level), levels_of(relief, level, relief.mipmapLevelCount - level)}, stated, over) : nil;
            const auto stepped = [&](id<MTLTexture> held, std::size_t step) {
                const id<MTLTexture> taken = dispatch_relief("weathering_shares", {shares, held, winds}, stated, over);
                return dispatch_relief("weathering_step", {grounds[(step + 1U) % 2U], held, taken, hardness, supply, exposure, level == smoothed ? runoff : nil, winds}, stated, over);
            };
            return std::ranges::fold_left(std::views::indices(steps), dispatch_relief("weathering_begin", {grounds[0], relief, coarse}, stated, over), stepped);
        };
        const auto ground = std::ranges::fold_left(std::views::iota(smoothed, levels) | std::views::reverse, id<MTLTexture>{nil}, settled);
        return {.ground = smoothed > 0U ? dispatch_relief("weathering_begin", {sized(MTLPixelFormatRGBA32Float, 0U), relief, ground}, stated) : ground, .runoff = runoff};
    }

    auto transport(id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash) -> id<MTLTexture> {
        constexpr auto sources = std::size_t{relief_planes};
        const id<MTLTexture> flow = dispatch_relief("relief_downslope", {image(MTLPixelFormatRG16Float, raster.width, raster.height), relief}, wash.slope);
        std::vector<id<MTLTexture> _Nullable> textures(2U * sources + 1U, nil);
        textures[0] = image(taken.pixelFormat, raster.width, raster.height);
        textures[sources] = taken;
        textures[2U * sources] = flow;
        auto path = wash.path;
        path.channel = wash.lane;
        path.steps = path.steps > 0U ? path.steps : relief_directions;
        return dispatch_relief("relief_transport", std::move(textures), path);
    }

    auto bake_exposure(Relief_survey& survey, const material_passes requested) -> std::optional<Exposure_maps> {
        const auto supplied = survey.external ? given : material_given{};
        const bool opens = supplied.sky == nullptr && requested.exposure != nullptr;
        const bool curves = supplied.curvature == nullptr && requested.finest > 0.0F;
        const bool weathers = supplied.ground == nullptr && requested.weathering != nullptr;
        const bool washes = requested.wash != nullptr;
        const bool groups = supplied.regions == nullptr && requested.grouping != nullptr;
        const bool reads = opens || curves || weathers || washes || !survey.fields.empty() || supplied.ground != nullptr;
        const auto levels = static_cast<std::size_t>(std::bit_width(std::max(raster.width, raster.height)));
        const id<MTLTexture> heights = reads ? storing.image({.format = MTLPixelFormatR32Float, .extent = raster, .levels = levels}) : nil;
        NS_VALID_UNTIL_END_OF_SCOPE const id<MTLTexture> relief = reads ? levels_of(heights, 0U) : nil;
        const id<MTLTexture> taken = washes ? image(requested.wash->lane == 0U ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float, raster.width, raster.height) : nil;
        const id<MTLTexture> divided = groups ? image(MTLPixelFormatRGBA32Float, raster.width, raster.height) : nil;
        const std::array formed{
            material_plane{.texture = (__bridge void*)relief, .property = material_property_coat_height},
            material_plane{.texture = (__bridge void*)taken, .property = washes ? requested.wash->property : material_property_base},
            material_plane{.texture = (__bridge void*)divided, .property = groups ? requested.grouping->property : material_property_base}
        };
        const auto planes = formed | std::views::filter([](const material_plane& plane) static { return plane.texture != nullptr; }) | std::ranges::to<std::vector>();
        write_planes(planes, survey.source, nil);
        std::ranges::for_each(std::views::iota(1UZ, reads ? levels : 1UZ), [&](std::size_t level) {
            const id<MTLTexture> coarse = levels_of(heights, level);
            dispatch("relief_statistics", MTLSizeMake(coarse.width, coarse.height, 1U), {coarse, levels_of(heights, level - 1U)}, {{.slot = 0U, .value = bytes(Relief_level{})}});
        });
        const auto sky_search = requested.exposure != nullptr ? *requested.exposure : Relief_exposure{};
        const id<MTLTexture> sky = opens ? measure_sky(heights, sky_search) : borrowed(supplied.sky);
        std::ranges::for_each(survey.fields, [&](const material_field& field) {
            auto search = sky_search;
            search.radius = field.radius;
            const auto opening = [&] { return opens && std::is_eq(field.radius <=> sky_search.radius) ? sky : measure_sky(heights, search); };
            const id<MTLTexture> mapped = field.kind == material_field_kind_cavity ? opening() : measure_curvature(heights, field.radius);
            survey.derived.push_back({.kind = field.kind, .radius = field.radius, .texture = mapped});
        });
        const auto grouping = [&](const material_grouping& rule) {
            return render_regions(
                label_regions(divided, {.low = rule.low, .high = rule.high, .step = rule.step, .channel = rule.lane, .diagonal = rule.diagonal, .capacity = rule.capacity}), {}, nil, nil);
        };
        const auto [ground, runoff] = weathers ? erode(heights, sky, *requested.weathering) : Erosion_maps{.ground = borrowed(supplied.ground), .runoff = borrowed(supplied.runoff)};
        const Exposure_maps found{
            .sky = sky,
            .curvature = borrowed(supplied.curvature),
            .ground = ground,
            .runoff = supplied.runoff != nullptr ? borrowed(supplied.runoff) : runoff,
            .regions = groups ? grouping(*requested.grouping) : borrowed(supplied.regions),
            .heights = curves || ground != nil ? heights : nil,
            .washed = washes ? transport(heights, taken, *requested.wash) : nil,
            .finest = requested.finest,
            .lane = washes ? requested.wash->lane : 0U
        };
        const bool stated = found.sky != nil || found.curvature != nil || found.runoff != nil || found.regions != nil;
        return stated || found.ground != nil || curves || washes ? std::optional{found} : std::nullopt;
    }

    auto survey_relief() -> void {
        const auto add_survey = [&](Relief_survey survey) -> std::size_t {
            const auto found = std::ranges::find_if(relief_surveys, [&](const Relief_survey& held) {
                return survey.source == held.source && survey.external == held.external && survey.exposure.has_value() == held.exposure.has_value()
                       && (!survey.exposure || std::ranges::equal(std::as_bytes(std::span{&*survey.exposure, 1UZ}), std::as_bytes(std::span{&*held.exposure, 1UZ})));
            });
            const auto added = [&] {
                relief_surveys.push_back(std::move(survey));
                return relief_surveys.size() - 1U;
            };
            return found == relief_surveys.end() ? added() : static_cast<std::size_t>(found - relief_surveys.begin());
        };
        const auto& surfaces = program.get().surfaces;
        const auto external = [&](std::size_t at) -> std::optional<std::size_t> { return at == surfaces.formed ? std::optional{add_survey({.source = at, .external = true})} : std::nullopt; };
        const auto reads_relief = [](const material_varying& control) static { return control.field.kind == material_field_kind_cavity || control.field.kind == material_field_kind_curvature; };
        stage_surveys[0].output = external(0U);
        std::vector<std::optional<std::size_t>> history(stage_surveys.size());
        history[0] = stage_surveys[0].output;
        std::ranges::for_each(upstream_stages(surfaces.nodes.size()), [&](std::size_t index) {
            const auto& node = surfaces.nodes[index];
            const auto at = index + 1U;
            auto& site = stage_surveys[at];
            const auto exposure = [&] {
                material_weathering found{};
                std::ranges::copy(node.record, std::as_writable_bytes(std::span{&found, 1UZ}).begin());
                found.burnish = 0.0F;
                return add_survey({.source = node.before, .exposure = found});
            };
            site.input = node.stage == weathering_stage ? std::optional{exposure()} : std::nullopt;
            const auto inherited = site.input.or_else([&] { return history[node.before]; });
            auto varying = node.varying | std::views::filter(reads_relief) | std::views::transform(&material_varying::field);
            const auto measured_fields = [&] { return std::ranges::empty(varying) ? std::nullopt : std::optional{add_survey({.source = node.before})}; };
            site.fields = inherited.or_else(measured_fields);
            std::ranges::for_each(site.fields, [&](std::size_t survey) {
                auto& fields = relief_surveys[survey].fields;
                std::ranges::for_each(varying | std::views::filter([&](const material_field& field) {
                    return std::ranges::none_of(fields, [&](const material_field& known) { return known.kind == field.kind && std::is_eq(known.radius <=> field.radius); });
                }),
                    [&](const material_field& field) { fields.push_back(field); });
            });
            site.output = external(at);
            history[at] = site.output.or_else([&] { return node.second == 0U || inherited == history[node.second] ? inherited : std::nullopt; });
        });
        std::ranges::for_each(relief_surveys, [&](Relief_survey& survey) {
            const auto process = [&] {
                const auto& exposure = *survey.exposure;
                const material_wash wash{
                    .property = material_property_deposit,
                    .slope = {.drift = exposure.weather.drift, .radius = exposure.weather.scale},
                    .path = {.distance = exposure.run, .decay = exposure.reach > 0.0F ? exposure.reach : exposure.run, .carried = transport_code_highest}
                };
                const material_passes settings{
                    .exposure = &exposure.sky, .weathering = exposure.weather.mobility > 0.0F ? &exposure.weather : nullptr, .wash = exposure.run > 0.0F ? &wash : nullptr, .finest = exposure.finest
                };
                return bake_exposure(survey, settings);
            };
            survey.around = survey.exposure ? process() : bake_exposure(survey, survey.external ? passes : material_passes{});
        });
    }

    // --- [OUTPUT]

    auto write_rows(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> rows, std::uint32_t mask, bool whole, metal_grid_origin source, std::uint32_t reduction) -> void {
        auto settings = region(tile, source);
        settings.rows = mask;
        settings.whole = whole ? 1U : 0U;
        settings.words = reduction;
        const auto samples = reduction * reduction;
        const auto step = side / reduction;
        const id<MTLBuffer> partials = samples > material_reduction_texels ? scratch_buffer("reduced area", sizeof(Material_area) * step * step) : nil;
        std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
            auto window = settings;
            window.word = index * material_reduction_texels;
            auto writing = pass({.name = reduction > 1U ? "material_reduce" : "material_rows"}, tile, {rows, borrowed(bake.domain.positions)}, {{3U, state}, {4U, partials}}, window);
            writing.weight = static_cast<double>(std::min<std::uint32_t>(material_reduction_texels, samples - window.word));
            enqueue(writing);
        });
    }

    auto export_plane(const Tile& tile, const material_plane& plane, id<MTLTexture> rows, std::uint32_t mask) -> void {
        const id<MTLTexture> output = borrowed(plane.texture);
        const float span = std::is_neq(plane.least <=> plane.most) ? plane.most - plane.least : 1.0F;
        auto settings = region(tile);
        settings.rows = mask;
        settings.property = plane.property;
        settings.lanes = program.get().library->lanes(plane.property);
        settings.scale = 1.0F / span;
        settings.bias = std::is_neq(plane.least <=> plane.most) ? -plane.least / span : 0.0F;
        enqueue(pass({.name = plane_kernel("material_export", output.pixelFormat)}, tile, {output, rows}, {}, settings));
    }

    auto pad_atlas(id<MTLTexture> donors_of, std::span<const material_plane> planes, std::span<const id<MTLTexture>> exports) -> void {
        const auto target = MTLSizeMake(donors_of.width, donors_of.height, 1U);
        const auto texels = target.width * target.height;
        const std::vector<Argument> arguments{
            {.slot = 0U, .value = Range{.buffer = storing.room<std::uint32_t>(texels)}},
            {.slot = 1U, .value = Range{.buffer = storing.room<std::uint32_t>(texels)}},
            {.slot = 2U, .value = Range{.buffer = storing.room<std::uint32_t>(texels)}},
            {.slot = 3U, .value = bytes(bake.domain.padding * bake.domain.padding)}
        };
        dispatch("atlas_rows", MTLSizeMake(target.height, 2U, 1U), {donors_of}, arguments, static_cast<double>(target.width));
        dispatch("atlas_nearest", MTLSizeMake(target.width, 1U, 1U), {donors_of}, arguments, static_cast<double>(target.height));
        std::ranges::for_each(
            std::views::zip(planes, exports) | std::views::filter([](const auto& pair) static { return std::get<0>(pair).property != material_property_coverage; }), [&](const auto& pair) {
                const auto& [plane, made] = pair;
                std::vector<id<MTLTexture> _Nullable> textures(relief_planes + 1U, nil);
                textures.front() = borrowed(plane.texture);
                textures.back() = made;
                dispatch(plane_kernel("chart_padding", made.pixelFormat), target, std::move(textures), arguments);
            });
    }

    auto encode() -> std::expected<void, Failure> {
        const auto stated = viewed(bake.planes, bake.plane_count);
        const auto whole = borrowed(bake.rows);
        const auto target = output_size(whole, stated);
        const bool pads = bake.domain.padding > 0U && bake.domain.positions != nullptr
                          && std::ranges::any_of(stated, [](const material_plane& plane) static { return plane.property != material_property_coverage; });
        const bool window = target.width != raster.width || target.height != raster.height;
        const id<MTLTexture> coverage = pads && window ? image(MTLPixelFormatR32Float, target.width, target.height) : nil;
        const auto exports = stated | std::views::transform([&](const material_plane& plane) {
            const id<MTLTexture> output = borrowed(plane.texture);
            return pads && plane.property != material_property_coverage ? image(output.pixelFormat, target.width, target.height) : output;
        }) | std::ranges::to<std::vector>();
        auto planes = std::views::zip(stated, exports) | std::views::transform([](const auto& pair) static {
            const auto& [plane, made] = pair;
            return material_plane{.texture = (__bridge void*)made, .property = plane.property, .least = plane.least, .most = plane.most, .reserved = 0U};
        }) | std::ranges::to<std::vector>();
        std::ranges::for_each(filled(coverage), [&](id<MTLTexture> mask) { planes.push_back({.texture = (__bridge void*)mask, .property = material_property_coverage}); });
        prepare_placement();
        find_seams();
        survey_relief();
        write_planes(planes, program.get().surfaces.nodes.size(), whole, bake.first, std::max(1U, bake.reduction));
        const auto covered = [&] {
            constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleRed};
            return required(levels_of(coverage, 0U, 1U, channels), nil, "the output window has no view of its chart coverage");
        };
        const auto donors = [&] { return window ? storing.kept(covered) : borrowed(bake.domain.positions); };
        const auto padded = [&] {
            std::ranges::for_each(filled(donors()), [&](id<MTLTexture> positions) { pad_atlas(positions, stated, exports); });
            return storing.outcome;
        };
        return pads && storing.outcome ? padded() : storing.outcome;
    }
};

// --- [INPUTS]

auto validate_bake(const material_program& program, const material_bake& bake, float footprint) -> std::expected<void, Failure> {
    const auto planes = viewed(bake.planes, bake.plane_count);
    const auto& domain = bake.domain;
    const auto& library = *program.library;
    const auto& [given, passes] = bake.environment;
    const auto* const outline = passes.outline;
    const auto mesh = borrowed(given.mesh);
    const std::array samples{
        borrowed(domain.positions),
        borrowed(given.relief),
        borrowed(given.normals),
        borrowed(given.sky),
        borrowed(given.curvature),
        borrowed(given.ground),
        borrowed(given.runoff),
        borrowed(given.hardness),
        borrowed(given.supply),
        mesh,
        borrowed(outline != nullptr ? outline->mask : nullptr)
    };
    const std::array labels{borrowed(domain.charts), borrowed(given.regions)};
    const auto rows = borrowed(bake.rows);
    const auto target = output_size(rows, planes);
    const auto reduction = std::max(1U, bake.reduction);
    const bool inside = bake.first.x < domain.width && bake.first.y < domain.height && std::max(1UZ, target.width) <= (domain.width - bake.first.x) / reduction
                        && std::max(1UZ, target.height) <= (domain.height - bake.first.y) / reduction;
    std::vector<id<MTLTexture> _Nullable> outputs{rows};
    outputs.append_range(planes | std::views::transform(&material_plane::texture) | std::views::transform(borrowed));
    const auto fits = [&](id<MTLTexture> _Nullable image) { return image.width == domain.width && image.height == domain.height; };
    const auto readable = [&](const auto& images, MTLDataType kind) {
        return std::ranges::all_of(images, [&](id<MTLTexture> _Nullable image) { return image == nil || (fits(image) && library.accepts(image, MTLTextureUsageShaderRead, kind)); });
    };
    const auto writable = [&](const material_plane& plane) {
        const auto output = borrowed(plane.texture);
        return output.width == target.width && output.height == target.height && library.accepts(output, MTLTextureUsageShaderWrite, pixel_type(output.pixelFormat)) && std::isfinite(plane.least)
               && std::isfinite(plane.most);
    };
    const auto& origin = domain.placement.origin;
    const auto& turn = domain.placement.turn;
    const std::array coordinates{origin.x, origin.y, origin.z, turn.x, turn.y, turn.z, turn.w, domain.overlap, domain.feather, passes.finest};
    const bool sampled = footprint > 0.0F;
    const auto search = passes.exposure != nullptr ? *passes.exposure : Relief_exposure{};
    const bool relief = passes.exposure != nullptr || passes.finest > 0.0F || passes.weathering != nullptr || passes.wash != nullptr || passes.outline != nullptr || passes.grouping != nullptr
                        || std::ranges::contains(program.surfaces.nodes, weathering_stage, &Node::stage) || given.normals != nullptr
                        || (!sampled && !program.fields(material_field_kind_cavity, material_field_kind_curvature).empty());
    const auto most = library.longest_side();
    return graphics::scheduling::valid(
        {{.holds = library.state_size > 0U && (library.share_size > 0U || std::ranges::all_of(program.surfaces.nodes, [](const Node& node) static { return node.varying.empty(); })),
             .reason = "the shader libraries lack the buffer layout of a required bake kernel"},
            {.holds = domain.width > 0U && domain.height > 0U && domain.width <= most && domain.height <= most, .reason = "the domain exceeds this device's texture dimensions or is empty"},
            {.holds = inside, .reason = "the output window and its source blocks must fit inside the domain"},
            {.holds = std::isfinite(domain.placement.texel) && (domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief && domain.placement.texel >= 0.0F)),
                .reason = "the domain states no finite meters per texel"},
            {.holds = std::ranges::all_of(coordinates, [](float value) static { return std::isfinite(value); }) && domain.overlap >= 0.0F && domain.feather >= 0.0F && passes.finest >= 0.0F,
                .reason = "the placement and relief scales must be finite, with nonnegative distances"},
            {.holds = domain.across <= metal_wrap_mode_code_mirror && domain.down <= metal_wrap_mode_code_mirror, .reason = "the domain uses an unknown wrapping mode"},
            {.holds = search.slices <= relief_slices && search.steps <= relief_steps && search.steps != 1U, .reason = "sky exposure takes up to 64 slices and 2 to 256 steps, 0 for the usual count"},
            {.holds = passes.weathering == nullptr || passes.weathering->steps <= std::max(domain.width, domain.height), .reason = "water travels at most the longer side of the domain"},
            {.holds = domain.padding <= 32767U, .reason = "padding reaches at most 32,767 texels"},
            {.holds = outline == nullptr || (outline->mask != nullptr && outline->channel < sizeof(simd_float4) / sizeof(float)), .reason = "an outline needs a mask and one of its four channels"},
            {.holds = outline == nullptr || std::max(domain.width, domain.height) <= (domain.across == metal_wrap_mode_code_periodic || domain.down == metal_wrap_mode_code_periodic ? 16384U : 32767U),
                .reason = "a drawn outline takes 16,384 texels a side where it repeats and 32,767 elsewhere"},
            {.holds = (passes.wash == nullptr || library.lanes(passes.wash->property) > passes.wash->lane)
                      && (passes.grouping == nullptr || library.lanes(passes.grouping->property) > passes.grouping->lane),
                .reason = "wash and grouping read a lane their property does not have"},
            {.holds = planes.size() == bake.plane_count && std::ranges::all_of(planes, [&](const material_plane& plane) { return library.lanes(plane.property) > 0U; }),
                .reason = "a plane or its property is missing"},
            {.holds = readable(samples, MTLDataTypeFloat) && readable(labels, MTLDataTypeUInt) && (mesh == nil || mesh.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the input maps must be readable on this device at the domain size, with unsigned chart and region labels and RGBA32Float mesh surroundings"},
            {.holds = std::ranges::all_of(planes, writable), .reason = "every plane needs a writable texture on this device at the common output size and a finite range"},
            {.holds = library.rows(rows, bake.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, samples, labels, program.images), .reason = "the bake destinations overlap one another or a material input"}});
}

auto validate_node(const Library& library, const material_node& node, std::size_t index) -> std::expected<void, Failure> {
    const auto stage = library.listing(node.stage);
    const auto record = viewed(static_cast<const std::byte*>(node.record), node.size);
    const auto varying = viewed(node.varying, node.varying_count);
    const auto refused = [&](const std::string& reason) { return failure(Cause::invalid, std::string{node.stage} + ": " + reason); };

    const auto limits = [&] -> std::expected<void, Failure> {
        const auto found = graphics::materials::broken(*stage, record, varying);
        return found ? refused(std::format("{} leaves its limits {} to {} or varies as another type", found->path, found->least, found->most)) : std::expected<void, Failure>{};
    };
    return !stage                                           ? failure(Cause::missing, std::string{node.stage} + " is in no opened listing")
           : node.before > index || node.second > index     ? refused("reads a surface formed after it")
           : stage->size != record.size()                   ? refused("the record holds " + std::to_string(record.size()) + " bytes and the shader reads " + std::to_string(stage->size))
           : (stage->surfaces == 2U) != (node.second != 0U) ? refused(stage->surfaces == 2U ? "takes a second surface" : "takes one surface")
           : varying.size() != node.varying_count || viewed(node.entries, node.entry_count).size() != node.entry_count ? refused("has no storage for its controls or entries")
                                                                                                                       : library.controls(*stage, varying).and_then(limits);
}

// --- [SUBMISSION]

auto encode_bake(const material_program& program, const material_bake& bake, float footprint, std::function<std::expected<void, Failure>(const Pass&)> send) -> std::expected<void, Failure> {
    return validate_bake(program, bake, footprint).and_then([&] {
        Bake_encoder work{.send = std::move(send), .program = program, .bake = bake, .footprint = footprint};
        return work.side < bake.reduction ? failure(Cause::out_of_memory, "one source block exceeds the available material state budget") : work.encode();
    });
}

auto baked(const material_program& program, const material_bake& bake, float footprint = 0.0F) -> std::expected<void, Failure> {
    Schedule schedule{*program.library->machine, program.library->queue, bake.pace, program.backing};
    return schedule.finish([&] { return encode_bake(program, bake, footprint, [&](const Pass& pass) { return schedule.run(pass); }); });
}

auto encoded(const material_program& program, const material_bake& bake, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    auto& pipelines = program.library->machine->pipelines();
    std::vector<Pass> passes{};
    const auto gathered = [&](const Pass& pass) -> std::expected<void, Failure> {
        passes.push_back(pass);
        return {};
    };
    const auto dispatch = [&](id<MTLComputeCommandEncoder> encoder) {
        const id backing = program.backing;
        NSMutableSet<id<MTLAllocation>>* const retained = commands.retainedReferences ? nil : [NSMutableSet new];
        const auto borrowed = graphics::scheduling::filled(backing != nil || retained != nil ? commands : nil);
        std::ranges::for_each(borrowed, [&](id<MTLCommandBuffer> consumer) {
            [consumer addCompletedHandler:^(id<MTLCommandBuffer>) {
                static_cast<void>(retained);
                static_cast<void>(backing);
            }];
        });
        return graphics::scheduling::encoded(pipelines, passes, encoder, retained);
    };
    const auto sent = [&] -> std::expected<void, Failure> {
        const auto taken = graphics::scheduling::load(pipelines, passes, bake.pace);
        return std::isinf(taken) ? failure(Cause::invalid, "no bake has timed every pass of this material yet")
               : taken > 1.0     ? failure(Cause::invalid, std::format("the requested bake needs {:.2f} times the time budget of one command", taken))
                                 : graphics::scheduling::with_encoder([commands computeCommandEncoder], "the command buffer opened no encoder", dispatch);
    };
    return commands.device != program.library->device()       ? failure(Cause::invalid, "the command buffer and program use different devices")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "the bake requires a command buffer still open for encoding")
                                                              : encode_bake(program, bake, 0.0F, gathered).and_then(sent);
}

}

// --- [PROGRAM_COMPILATION]

auto graphics::materials::library_of(const material_program& program) -> const Library& { return *program.library; }

auto graphics::materials::compile_program(const Library& library, std::vector<Node> nodes, std::size_t formed, id _Nullable backing)
    -> std::expected<std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>, Failure> {
    const auto supported = [&](const Node& node) -> std::expected<void, Failure> {
        const auto bound = [&](const material_varying& control) {
            const auto& field = control.field;
            return field.kind == material_field_kind_image ? library.accepts(borrowed(field.image), MTLTextureUsageShaderRead) : field.image == nullptr;
        };
        const auto local = [](const material_varying& control) static { return control.offset == offsetof(material_weathering, burnish) && control.lanes == 1U; };
        return !std::ranges::all_of(node.varying, bound)           ? failure(Cause::invalid, node.stage + " requires a readable 2D texture on the library device for each image field")
               : node.stage != weathering_stage                    ? std::expected<void, Failure>{}
               : node.record.size() != sizeof(material_weathering) ? failure(Cause::invalid, "incompatible weathering record")
               : !std::ranges::all_of(node.varying, local)         ? failure(Cause::unsupported, "weathering measures the whole surface with one set of process controls. Only burnish may vary")
                                                                   : std::expected<void, Failure>{};
    };
    const auto prepare = [&] {
        return library.machine->pipelines().prepare(
            nodes | std::views::transform([](const Node& node) static { return stage_kernel(node.stage, !node.varying.empty()); }) | std::ranges::to<std::vector>());
    };
    return each(nodes, supported).and_then(prepare).transform([&] {
        return std::unique_ptr<material_program, std::constant_wrapper<material_program_destroy>>{new material_program(library, std::move(nodes), formed, backing)};
    });
}

// --- [RASTERIZATION]

auto graphics::materials::rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint32_t wanted) -> std::expected<Baked_maps, Failure> {
    const material_bake bake{.domain = domain, .pace = pace};
    const auto device = program.library->device();
    const auto surveyed = [&](id<MTLBuffer> found) {
        Schedule schedule{*program.library->machine, program.library->queue, pace, program.backing};
        Bake_encoder work{.send = [&](const Pass& pass) { return schedule.run(pass); }, .program = program, .bake = bake};
        const auto count = program.surfaces.nodes.size();
        const auto tiles = tiles_over(work.side, domain.width, domain.height);
        id<MTLBuffer> state = nil;
        const auto compared = [&](const Tile& tile) {
            auto settings = work.region(tile);
            settings.rows = wanted;
            state = work.bake_tile(tile, count);
            work.enqueue(Bake_encoder::pass({.name = "material_rows_compared"}, tile, {}, {{0U, found}, {3U, state}}, settings));
            return work.storing.outcome;
        };
        const auto kept = [&] -> std::expected<Baked_maps, Failure> {
            const auto& survey = *static_cast<const material_survey*>(found.contents);
            const auto rows = survey.varying;
            const auto texel = domain.placement.texel;
            const packed_float2 extent{texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)};
            const auto formed = [&](id<MTLTexture> _Nullable image) {
                return Baked_maps{.maps = {.uniform_texel = survey.texel, .rows = (__bridge void*)image, .row_mask = rows, .extent = extent}, .rows = image};
            };
            const auto written = [&](id<MTLTexture> image) {
                return schedule
                    .finish([&] {
                        return each(tiles, [&](const Tile& tile) {
                            work.write_rows(tile, tiles.size() == 1U ? state : work.bake_tile(tile, count), image, rows, true, tile.first, 1U);
                            return work.storing.outcome;
                        });
                    })
                    .transform([&] { return formed(image); });
            };
            return rows == 0U ? std::expected<Baked_maps, Failure>{formed(nil)}
                              : texture(device, {.format = MTLPixelFormatRGBA32Float, .extent = work.raster, .slices = static_cast<std::size_t>(std::popcount(rows))}).and_then(written);
        };
        return schedule
            .finish([&] {
                work.survey_relief();
                return each(tiles, compared);
            })
            .and_then(kept);
    };
    return validate_bake(program, bake, 0.0F).and_then([&] { return graphics::scheduling::buffer(device, bytes(material_survey{})); }).and_then(surveyed);
}

// --- [INTERFACE]

auto material_interface_digest() noexcept -> uint64_t { return material_shaders_interface_digest; }

auto material_interface_resolve(uint64_t expected_digest) noexcept -> const material_interface* _Nullable {
#define MATERIAL_ADDRESS(name, ...) .name = material_##name,
    static constexpr material_interface functions{MATERIAL_OPERATIONS(MATERIAL_ADDRESS)};
#undef MATERIAL_ADDRESS
    return expected_digest == material_shaders_interface_digest ? &functions : nullptr;
}

// --- [ERRORS]

auto material_error_message_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->message.c_str() : ""; }

auto material_error_place_read(const material_error* _Nullable error) noexcept -> const char* { return error != nullptr ? error->place.c_str() : ""; }

auto material_error_destroy(const material_error* _Nullable error) noexcept -> void { std::default_delete<const material_error>{}(error); }

// --- [LIBRARY]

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
                auto made = std::make_shared<Library>(std::move(machine), queue);
                return each(viewed(shaders, count), [&](const material_shaders& source) { return made->open(source); }).and_then([&] { return made->describe(); }).transform([&] {
                    *library = std::make_unique<material_library>(std::move(made)).release();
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
    *stages = library->state->stages.data();
    return library->state->stages.size();
}

auto material_library_parts_read(const material_library* library, const material_stage* _Nullable* _Nonnull parts) noexcept -> size_t {
    *parts = library->state->parts.data();
    return library->state->parts.size();
}

auto material_library_channels_read(const material_library* library, const material_channel* _Nullable* _Nonnull channels) noexcept -> size_t {
    *channels = library->state->channels.data();
    return library->state->channels.size();
}

auto material_library_usage_read(const material_library* library) noexcept -> material_usage {
    const auto [longest, seconds, peak] = library->state->machine->usage();
    return {.longest = longest, .seconds = seconds, .peak = peak};
}

auto material_library_destroy(material_library* _Nullable library) noexcept -> void { std::default_delete<material_library>{}(library); }

// --- [PROGRAM]

auto material_program_create(material_library* library, const material_graph* graph, material_program* _Nullable* _Nonnull program, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto nodes = viewed(graph->nodes, graph->count);
        const auto prepare = [&] {
            return graphics::materials::compile_program(
                *library->state, nodes | std::views::transform(graphics::materials::kept) | std::ranges::to<std::vector>(), graph->formed > 0U ? graph->formed : nodes.size())
                .transform([&](auto compiled) { *program = compiled.release(); });
        };
        return graph->formed > nodes.size() || !std::in_range<std::uint32_t>(nodes.size())
                   ? failure(Cause::invalid, "the node count or relief source is outside the graph")
                   : each(std::views::indices(nodes.size()), [&](std::size_t index) { return validate_node(*library->state, nodes[index], index); }).and_then(prepare);
    }));
}

auto material_program_graph_read(const material_program* program) noexcept -> const material_graph* { return &program->surfaces.graph; }

auto material_program_bake(material_program* program, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] { return baked(*program, *bake); }));
}

auto material_program_encode(material_program* program, void* command_buffer, const material_bake* bake, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(target_of(error), contain([&] { return encoded(*program, *bake, (__bridge id<MTLCommandBuffer>)command_buffer); }));
}

auto material_program_sample(
    material_program* program, const packed_float3* points, size_t count, float footprint, material_property property, packed_float4* values, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(target_of(error), contain([&] -> std::expected<void, Failure> {
        const auto capacity = std::clamp(count, 1UZ, std::size_t{largest_tile} * largest_tile);
        const auto width = static_cast<std::size_t>(std::ceil(std::sqrt(static_cast<double>(capacity))));
        const auto height = (capacity + width - 1U) / width;
        const auto image = [&] { return texture(program->library->device(), {.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(width, height, 1U)}, MTLResourceStorageModeShared); };
        const auto measured = [&](id<MTLTexture> positions, id<MTLTexture> output) {
            std::vector<simd_float4> held(width * height);
            const auto whole = MTLRegionMake2D(0U, 0U, width, height);
            const auto row = width * sizeof(simd_float4);
            void* const destination = values;
            const auto result = viewed(static_cast<std::byte*>(destination), count * sizeof(packed_float4));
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
            return each(std::views::indices(1U + (count - 1U) / held.size()), [&](std::size_t index) {
                const auto first = index * held.size();
                const auto size = std::min(held.size(), count - first);
                const auto batch = viewed(points, count).subspan(first, size);
                std::ranges::transform(batch, held.begin(), [](const packed_float3& point) static { return simd_float4{point.x, point.y, point.z, 1.0F}; });
                std::ranges::fill(std::span{held}.subspan(size), simd_float4{});
                [positions replaceRegion:whole mipmapLevel:0U withBytes:held.data() bytesPerRow:row];
                return baked(*program, bake, footprint).transform([&] {
                    [output getBytes:held.data() bytesPerRow:row fromRegion:whole mipmapLevel:0U];
                    std::ranges::copy(std::as_bytes(std::span{held}.first(size)), result.subspan(first * sizeof(packed_float4)).begin());
                });
            });
        };
        const auto raster_field = [](const material_field& field) static {
            return field.kind == material_field_kind_cavity || field.kind == material_field_kind_curvature || (field.kind == material_field_kind_identity && field.property == material_property_region)
                   || (field.kind == material_field_kind_image && (field.space == material_field_space_raster || field.scale <= 0.0F));
        };
        return count == 0U                                        ? std::expected<void, Failure>{}
               : !(footprint > 0.0F) || !std::isfinite(footprint) ? failure(Cause::invalid, "a sample states the finite width it covers in meters")
               : std::ranges::contains(program->surfaces.nodes, weathering_stage, &Node::stage)
                       || std::ranges::any_of(program->fields(material_field_kind_cavity, material_field_kind_curvature, material_field_kind_identity, material_field_kind_image), raster_field)
                   ? failure(Cause::unsupported, "the program needs a prepared raster for its measurements or field coordinates")
                   : image().and_then([&](id<MTLTexture> positions) { return image().and_then([&](id<MTLTexture> output) { return measured(positions, output); }); });
    }));
}

auto material_program_destroy(material_program* _Nullable program) noexcept -> void { std::default_delete<material_program>{}(program); }
