#include "bake.h"

#import <Metal/MTL4ComputeCommandEncoder.h>
#import <Metal/MTLCommandBuffer.h>
#import <Metal/MTLTexture.h>
#include <simd/geometry.h>
#include <simd/simd.h>

#include <bit>
#include <cmath>
#include <cstddef>
#include <deque>
#include <limits>
#include <map>
#include <numbers>
#include <string_view>

#include "graphics/imaging/relief/conversion.h"
#include "graphics/imaging/relief/exposure.h"
#include "graphics/imaging/relief/profiles.h"
#include "graphics/imaging/relief/regions.h"
#include "graphics/imaging/relief/transport.h"
#include "graphics/imaging/relief/weathering.h"
#include "graphics/scheduling/transients.hpp"
#include "library.hpp"
#include "weathering/exposure.h"

using graphics::materials::answered;
using graphics::materials::Baked_maps;
using graphics::materials::borrowed;
using graphics::materials::independent;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::Node;
using graphics::materials::pixel_type;
using graphics::materials::Program;
using graphics::materials::stage_kernel;
using graphics::materials::weathering_stage;
using graphics::scheduling::Argument;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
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
using graphics::scheduling::Timing;
using graphics::scheduling::viewed;

struct material_window {
    const material_plane* _Nullable planes;
    std::size_t plane_count;
    void* _Nullable rows;
    std::uint32_t row_mask;
    metal_grid_origin first;
    std::uint32_t reduction;
};

struct material_cost {
    std::uint64_t bytes;
    std::uint64_t least;
    double seconds;
    std::uint32_t parts;
};

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto largest_tile = 256U;
constexpr auto largest_part = 16L * largest_tile;
constexpr auto usual_memory = 0.25F;
constexpr auto surface_share = 0.25;
constexpr auto pyramid_share = 4.0 / 3.0;
constexpr auto coarsest_side = 64U;
constexpr auto seam_clearance = 3U;
constexpr auto least_closed_side = 2U * (2U + seam_clearance);
constexpr auto exposure_radius_fraction = 1.0F / 16.0F;
constexpr auto texels_per_region = 16UZ;
constexpr auto level_precision = 1.0 / 256.0;
constexpr Relief_relaxation usual_relaxation{.relaxation = 0.8F, .passes = 8U};

constexpr std::array derived_rows{
    std::pair{material_property_color, material_stored_rows(material_property_base, material_property_conductor, material_property_conductor_weight, material_property_opacity)},
    std::pair{material_property_normal, material_stored_rows(material_property_slope)},
    std::pair{material_property_coat_normal, material_stored_rows(material_property_coat_slope)},
    std::pair{material_property_resolved_roughness, material_stored_rows(material_property_roughness, material_property_slope_variance)},
    std::pair{material_property_coat_resolved_roughness, material_stored_rows(material_property_coat_roughness, material_property_coat_slope_variance)},
    std::pair{material_property_direction, material_stored_rows(material_property_anisotropy)}
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [WINDOWS]

struct Window {
    simd_long2 first{};
    simd_long2 size{};

    auto end() const -> simd_long2 { return first + size; }

    auto texels() const -> double { return static_cast<double>(size.x) * static_cast<double>(size.y); }

    auto joined(const Window& other) const -> Window {
        const auto start = simd_min(first, other.first);
        return {.first = start, .size = simd_max(end(), other.end()) - start};
    }
};

struct Tile {
    metal_grid_origin first;
    std::uint32_t width;
    std::uint32_t height;
    simd_long2 lattice{static_cast<long>(first.x), static_cast<long>(first.y)};
};

struct Support {
    long margin{1};
    long level{};

    auto joined(Support other) const -> Support { return {.margin = std::max(margin, other.margin), .level = std::max(level, other.level)}; }
};

// --- [RELIEF]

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
    std::uint32_t windowed;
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

struct Relief_requests {
    material_given supplied{};
    Relief_exposure search{};
    bool opens{};
    std::optional<Relief_weathering> weathering{};
    std::optional<material_wash> wash{};
    std::optional<material_grouping> grouping{};
    float finest{};

    auto whole() const -> bool { return weathering || grouping; }
};

struct Relief_forming {
    id<MTLTexture> _Nullable heights;
    id<MTLTexture> _Nullable relief;
    id<MTLTexture> _Nullable taken;
    id<MTLTexture> _Nullable divided;
};

struct Relief_survey {
    std::size_t source;
    bool external{};
    std::optional<material_weathering> exposure{};
    std::vector<material_field> fields{};
    std::vector<Relief_field_map> derived{};
    std::optional<Exposure_maps> around{};
    std::optional<Window> covered{};
    Window mapped{};

    auto answers(const Relief_survey& other) const -> bool {
        const auto same = [](const auto& held, const auto& wanted) static { return std::ranges::equal(std::as_bytes(std::span{held}), std::as_bytes(std::span{wanted})); };
        return source == other.source && external == other.external && exposure.has_value() == other.exposure.has_value()
               && (!exposure || same(std::span{&*exposure, 1UZ}, std::span{&*other.exposure, 1UZ})) && same(fields, other.fields);
    }
};

struct Stage_surveys {
    std::optional<std::size_t> input{};
    std::optional<std::size_t> output{};
    std::optional<std::size_t> fields{};

    auto each() const { return std::array{input, output, fields}; }
};

struct Stage_buffers {
    id<MTLBuffer> record;
    id<MTLBuffer> _Nullable controls{};
    const Relief_field_map* _Nullable fields{};
};

// --- [INPUTS]

struct Environment {
    explicit Environment(const material_environment& stated)
        : given{stated.given},
          relaxation{target_of(stated.passes.relaxation)},
          exposure{target_of(stated.passes.exposure)},
          weathering{target_of(stated.passes.weathering)},
          wash{target_of(stated.passes.wash)},
          grouping{target_of(stated.passes.grouping)},
          outline{target_of(stated.passes.outline)},
          finest{stated.passes.finest} {}

    material_given given;
    std::optional<Relief_relaxation> relaxation;
    std::optional<Relief_exposure> exposure;
    std::optional<Relief_weathering> weathering;
    std::optional<material_wash> wash;
    std::optional<material_grouping> grouping;
    std::optional<material_outline> outline;
    float finest;

    auto samples() const -> std::array<id<MTLTexture> _Nullable, 10U> {
        return {
            borrowed(given.relief),
            borrowed(given.normals),
            borrowed(given.sky),
            borrowed(given.curvature),
            borrowed(given.ground),
            borrowed(given.runoff),
            borrowed(given.hardness),
            borrowed(given.supply),
            borrowed(given.mesh),
            borrowed(outline ? outline->mask : nullptr)
        };
    }
};

struct Output {
    std::vector<material_plane> planes{};
    std::vector<id<MTLTexture>> held{};
    id<MTLTexture> _Nullable rows{};
    std::uint32_t row_mask{};
    metal_grid_origin first{};
    std::uint32_t reduction{1U};

    explicit Output(std::vector<material_plane> wanted)
        : planes{std::move(wanted)}, held{retained(planes, nil)} {}

    explicit Output(const material_window& window)
        : planes{viewed(window.planes, window.plane_count) | std::ranges::to<std::vector>()},
          rows{borrowed(window.rows)},
          row_mask{window.row_mask},
          first{window.first},
          reduction{std::max(1U, window.reduction)} {
        held.assign_range(retained(planes, rows));
    }

    static auto retained(std::span<const material_plane> planes, id<MTLTexture> _Nullable rows) -> std::vector<id<MTLTexture>> {
        return std::views::concat(planes | std::views::transform(&material_plane::texture) | std::views::transform(borrowed), std::views::single(rows))
               | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
               | std::ranges::to<std::vector<id<MTLTexture>>>();
    }

    auto size() const -> MTLSize {
        const auto target = rows != nil || planes.empty() ? rows : borrowed(planes.front().texture);
        return MTLSizeMake(target.width, target.height, 1U);
    }

    auto source() const -> Window {
        const auto extent = size();
        const simd_long2 target{static_cast<long>(extent.width), static_cast<long>(extent.height)};
        return {.first = {static_cast<long>(first.x), static_cast<long>(first.y)}, .size = target * static_cast<long>(reduction)};
    }
};

struct Padded_output {
    Output formed;
    id<MTLTexture> _Nullable coverage{};
    std::vector<id<MTLTexture>> exports{};
    bool pads{};
};

// --- [KEPT_SURFACES]

struct Surface_cut {
    std::size_t at;
    std::map<std::array<std::uint32_t, 6U>, std::map<std::size_t, id<MTLBuffer>>> tiles{};
};

enum class Step_kind : std::uint8_t { work, expansion, end };

struct Step {
    Step_kind kind{Step_kind::work};
    std::function<void()> run;
};

struct Memory_plan {
    simd_long2 part{};
    double peak{};
    double least{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [KERNELS]

auto plane_kernel(std::string name, MTLPixelFormat format) -> std::string {
    const auto type = pixel_type(format);
    return type == MTLDataTypeUInt ? name + "_counts" : type == MTLDataTypeInt ? name + "_integer" : name;
}

constexpr auto property_rows(material_property property) -> std::uint32_t {
    const auto* const found = std::ranges::find(derived_rows, property, &std::pair<material_property, std::uint32_t>::first);
    return found != derived_rows.end() ? found->second : material_stored_rows(property);
}

// --- [STEPPING]

template <std::predicate Remains, std::invocable Advance>
auto repeated(Remains remains, Advance advance) -> std::expected<void, Failure> {
    std::expected<void, Failure> outcome{};
    while (outcome && std::invoke(remains)) {
        outcome = std::invoke(advance);
    }
    return outcome;
}

// --- [LATTICE]

auto remainder_of(long value, long divisor) -> long { return (value % divisor + divisor) % divisor; }

auto floor_of(long value, long step) -> long { return value - remainder_of(value, step); }

auto spans(const Window& window, int axis, simd_long2 extent) -> bool { return window.first[axis] == 0L && window.size[axis] == extent[axis]; }

auto segments_of(long first, long size, long length, long step) -> std::vector<std::pair<long, long>> {
    const auto start = floor_of(first, length);
    return std::views::indices(static_cast<std::size_t>((first + size - start + length - 1L) / length))
           | std::views::transform([=](std::size_t repeat) {
                 const auto near = std::max(first, start + static_cast<long>(repeat) * length);
                 const auto far = std::min(first + size, start + (static_cast<long>(repeat) + 1L) * length);
                 return std::views::indices(static_cast<std::size_t>((far - near + step - 1L) / step)) | std::views::transform([=](std::size_t index) {
                     const auto from = near + static_cast<long>(index) * step;
                     return std::pair{from, std::min(step, far - from)};
                 });
             })
           | std::views::join
           | std::ranges::to<std::vector>();
}

auto tiles_in(const Window& window, simd_long2 extent, long step) -> std::vector<Tile> {
    const auto columns = segments_of(window.first.x, window.size.x, extent.x, step);
    const auto rows = segments_of(window.first.y, window.size.y, extent.y, step);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Tile{
            .first = {.x = static_cast<std::uint32_t>(remainder_of(left, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(top, extent.y))},
            .width = static_cast<std::uint32_t>(width),
            .height = static_cast<std::uint32_t>(height),
            .lattice = {left, top}
        };
    }) | std::ranges::to<std::vector>();
}

auto parts_of(const Window& window, simd_long2 side) -> std::vector<Window> {
    const auto columns = segments_of(0L, window.size.x, window.size.x, side.x);
    const auto rows = segments_of(0L, window.size.y, window.size.y, side.y);
    return std::views::indices(columns.size() * rows.size()) | std::views::transform([&](std::size_t index) {
        const auto [left, width] = columns[index % columns.size()];
        const auto [top, height] = rows[index / columns.size()];
        return Window{.first = window.first + simd_long2{left, top}, .size = {width, height}};
    }) | std::ranges::to<std::vector>();
}

// --- [SUPPORT]

auto disc_support(float radius, float texel) -> Support {
    constexpr auto box = 1.0 / 12.0;
    constexpr auto spline = 4.0 * box;
    const auto reach = static_cast<double>(radius) / static_cast<double>(texel);
    const auto level = static_cast<long>(std::ceil(std::max(0.0, 0.5 * std::log2((0.25 * reach * reach + box) / (box + spline))) + level_precision));
    return {.margin = 3L << level, .level = level};
}

auto horizon_support(const Relief_exposure& search, float texel) -> Support {
    const auto distance = std::min(static_cast<double>(relief_side), static_cast<double>(search.radius) / static_cast<double>(texel));
    const auto farthest = std::log2(std::max(distance, 1.0));
    const auto pace = farthest / (std::max(search.steps, 2U) - 1U);
    const auto breadth = std::log2(std::max(std::numbers::ln2 * pace, static_cast<double>(std::numeric_limits<float>::min())));
    const auto level = static_cast<long>(std::ceil(std::max(0.0, farthest + breadth) + level_precision));
    return distance < 1.0 ? Support{} : Support{.margin = static_cast<long>(std::ceil(distance)) + (1L << level), .level = level};
}

}

// --- [DOMAIN]

struct material_raster {
    material_raster(std::shared_ptr<const Program> stated, const material_domain& over, const material_environment& around, float share, scheduling_pace paced, float width = 0.0F)
        : program{std::move(stated)},
          bounds{over},
          environment{around},
          pace{paced},
          footprint{width},
          budget{static_cast<double>(share > 0.0F ? share : usual_memory) * static_cast<double>(graphics::materials::available(program->library->device()))} {
        open_program();
        resize(1U);
    }

    material_raster(material_raster&&) = delete;

    std::shared_ptr<const Program> program;
    material_domain bounds;
    Environment environment;
    scheduling_pace pace;
    float footprint;
    double budget;
    std::function<std::expected<void, Failure>(const Pass&)> send{};
    std::vector<id<MTLTexture>> supplied{
        std::views::concat(environment.samples(), std::array{borrowed(bounds.positions), borrowed(bounds.charts), borrowed(environment.given.regions)})
        | std::views::filter([](id<MTLTexture> _Nullable texture) static { return texture != nil; })
        | std::ranges::to<std::vector<id<MTLTexture>>>()
    };
    Relief_domain domain{.texel_size = bounds.placement.texel, .across = bounds.across, .down = bounds.down};
    simd_long2 extent{static_cast<long>(bounds.width), static_cast<long>(bounds.height)};
    MTLSize raster{MTLSizeMake(bounds.width, bounds.height, 1U)};
    Storing storing{.device = program->library->device()};
    std::size_t state_size{program->library->state_size};
    std::size_t share_size{program->library->share_size};
    std::size_t value_size{};
    std::uint32_t side{};
    std::size_t tile_texels{};
    std::vector<Stage_buffers> stage_buffers{};
    std::vector<Relief_survey> relief_surveys{};
    std::vector<Stage_surveys> stage_surveys{};
    std::map<std::size_t, std::vector<std::size_t>> branches{};
    std::unordered_map<std::string, id<MTLBuffer>> scratch{};
    std::array<Tile_seam, 2U> cuts{};
    std::optional<Placement_maps> placement{};
    std::vector<Surface_cut> kept{};
    std::map<std::size_t, Relief_forming> forming{};
    std::vector<std::byte> request{};
    std::deque<Step> steps{};
    std::map<std::pair<std::uint32_t, std::uint32_t>, id<MTLTexture>> row_scratch{};
    std::array<long, 5U> kept_place{};
    Memory_plan plan{};
    double parts_done{};
    double parts_queued{};
    double steps_done{};
    bool seamed{};
    bool surveyed{};
    bool keeping{};
    float feather{std::max(1.0F,
        std::min(bounds.feather / bounds.placement.texel,
            std::floor(0.5F * (static_cast<float>(std::min({std::uint32_t{material_cut_columns}, bounds.width / 2U, bounds.height / 2U})) - float{seam_clearance}))))};

    auto nodes() const -> const std::vector<Node>& { return program->surfaces.nodes; }

    // --- [PASSES]

    auto enqueue(const Pass& pass) -> void {
        storing.outcome = storing.outcome.and_then([&] { return send(pass); });
    }

    auto region(const Tile& tile, metal_grid_origin continued = {}) const -> Material_region {
        auto place = bounds.placement;
        const auto& turn = place.turn;
        place.turn = simd_length_squared(simd_float4{turn.x, turn.y, turn.z, turn.w}) > 0.0F ? turn : metal_packed_quaternion{0.0F, 0.0F, 0.0F, 1.0F};
        return {
            .placement = place,
            .domain = domain,
            .extent = {.x = bounds.width, .y = bounds.height},
            .first = tile.first,
            .continued = continued,
            .stride = side,
            .feather = feather,
            .footprint = footprint,
            .mapped = tile.first,
            .measured = domain,
        };
    }

    auto region_within(const Tile& tile, const Relief_survey& survey) const -> Material_region {
        auto settings = region(tile);
        const auto place = [&](int axis, std::uint32_t first) { return spans(survey.mapped, axis, extent) ? first : static_cast<std::uint32_t>(tile.lattice[axis] - survey.mapped.first[axis]); };
        settings.mapped = {.x = place(0, tile.first.x), .y = place(1, tile.first.y)};
        settings.measured = domain_over(survey.mapped);
        return settings;
    }

    auto domain_over(const Window& window) const -> Relief_domain {
        const auto wrap = [&](int axis, metal_wrap_mode_code stated) { return spans(window, axis, extent) || stated != metal_wrap_mode_code_periodic ? stated : metal_wrap_mode_code_clamp; };
        return {.texel_size = domain.texel_size, .across = wrap(0, domain.across), .down = wrap(1, domain.down)};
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

    auto dispatch(std::string kernel, MTLSize grid, std::vector<id<MTLTexture> _Nullable> textures, std::vector<Argument> arguments, double weight = 1.0, MTLSize origin = {}) -> void {
        arguments.insert(arguments.end(), std::ranges::contains(arguments, 1U, &Argument::slot) ? 0U : 1U, Argument{.slot = 1U, .value = bytes(domain)});
        enqueue({.kernel = {.name = std::move(kernel)}, .grid = grid, .origin = origin, .textures = std::move(textures), .arguments = std::move(arguments), .weight = weight});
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

    auto image(MTLPixelFormat format, simd_long2 size) -> id<MTLTexture> { return image(format, static_cast<std::size_t>(size.x), static_cast<std::size_t>(size.y)); }

    // --- [STAGES]

    auto upstream_stages(std::size_t count) -> const std::vector<std::size_t>& {
        const auto found = branches.find(count);
        const auto traced = [&] -> const std::vector<std::size_t>& {
            std::vector<bool> used(count + 1U);
            used[count] = true;
            const auto stages = std::views::indices(count);
            std::ranges::for_each(stages | std::views::reverse, [&](std::size_t index) {
                const auto& node = nodes()[index];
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

    auto encode_stage(const Tile& tile, std::size_t index, id<MTLBuffer> before, id<MTLBuffer> _Nullable second, id<MTLBuffer> after, std::optional<const Relief_survey&> measured) -> void {
        const auto& node = nodes()[index];
        const auto derived = measured.transform([](const Relief_survey& survey) static { return std::span<const Relief_field_map>{survey.derived}; }).value_or(std::span<const Relief_field_map>{});
        auto settings = measured ? region_within(tile, *measured) : region(tile);
        settings.windowed = measured ? 1U : 0U;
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
        operation.timing = program->timings[index];
        enqueue(operation);
    }

    auto live_at(std::size_t cut) -> std::vector<std::size_t> {
        auto read = upstream_stages(nodes().size())
                    | std::views::filter([=](std::size_t index) { return index >= cut; })
                    | std::views::transform([&](std::size_t index) {
                          const auto& node = nodes()[index];
                          return std::array{std::size_t{node.before}, node.second != 0U ? std::size_t{node.second} : std::size_t{node.before}};
                      })
                    | std::views::join
                    | std::views::filter([=](std::size_t surface) { return surface <= cut; })
                    | std::ranges::to<std::vector>();
        std::ranges::sort(read);
        read.erase(std::ranges::unique(read).begin(), read.end());
        return read;
    }

    auto encode_stages(const Tile& tile, metal_grid_origin continued, std::size_t count) -> id<MTLBuffer> {
        const std::array key{tile.first.x, tile.first.y, tile.width, tile.height, continued.x, continued.y};
        const bool finishes = keeping && count == nodes().size();
        const auto resumed = std::ranges::find_last_if(kept, [&](const Surface_cut& cut) { return finishes && cut.tiles.contains(key); });
        const auto start = resumed.empty() ? std::nullopt : std::optional{resumed.front().at};
        auto owned = start ? resumed.front().tiles.at(key) : std::map<std::size_t, id<MTLBuffer>>{};
        auto taking = kept | std::views::filter([&](const Surface_cut& cut) { return finishes && (!start || cut.at > *start); });
        std::ranges::for_each(taking, [&](const Surface_cut& cut) {
            std::ranges::for_each(live_at(cut.at) | std::views::filter([&](std::size_t surface) { return !start || surface > *start; }),
                [&](std::size_t surface) { owned.try_emplace(surface, storing.room<std::byte>(state_size * side * tile.height)); });
        });
        const auto state = [&](std::size_t surface) {
            const auto held = owned.find(surface);
            return held != owned.end() ? held->second
                                       : scratch_buffer("state " + std::to_string(continued.x + 2U * continued.y) + ' ' + std::to_string(program->slots[surface]), state_size * tile_texels);
        };
        const auto surround = [&](const Relief_survey& survey, id<MTLBuffer> _Nullable before, id<MTLBuffer> after) {
            std::ranges::for_each(target_of(survey.around ? &*survey.around : nullptr), [&](const Exposure_maps& held) {
                auto settings = region_within(tile, survey);
                settings.finest = held.finest;
                settings.lane = held.lane;
                settings.windowed = held.windowed;
                enqueue(pass({.name = "material_surrounded"},
                    tile,
                    {held.sky, held.curvature, held.ground, held.runoff, held.regions, held.heights, held.washed, borrowed(environment.given.mesh)},
                    {{3U, before}, {4U, after}},
                    settings));
            });
        };
        const auto survey_of = [&](std::optional<std::size_t> index) { return index.transform([&](std::size_t at) -> const Relief_survey& { return relief_surveys[at]; }); };
        const auto apply = [&](std::size_t surface) {
            std::ranges::for_each(surveyed ? survey_of(stage_surveys[surface].output) : std::nullopt, [&](const Relief_survey& survey) { surround(survey, nil, state(surface)); });
        };
        const auto maps = placement.value_or(Placement_maps{});
        std::ranges::for_each(start ? std::nullopt : std::optional{region(tile, continued)}, [&](const Material_region& settings) {
            enqueue(pass({.name = "material_placed"},
                tile,
                {borrowed(bounds.positions), borrowed(bounds.charts), maps.relief, maps.distances, maps.units, maps.cuts, maps.lifts, borrowed(environment.given.mesh)},
                {{4U, state(0U)}},
                settings));
            apply(0U);
        });
        std::ranges::for_each(upstream_stages(count) | std::views::filter([&](std::size_t index) { return !start || index >= *start; }), [&](std::size_t index) {
            const auto& node = nodes()[index];
            const auto site = surveyed ? stage_surveys[index + 1U] : Stage_surveys{};
            const auto input = survey_of(site.input).and_then([](const Relief_survey& survey) static { return survey.around ? std::optional<const Relief_survey&>{survey} : std::nullopt; });
            const auto scoped = [&] {
                const id<MTLBuffer> buffer = scratch_buffer("exposure input", state_size * tile_texels);
                surround(*input, state(node.before), buffer);
                return buffer;
            };
            encode_stage(tile, index, input ? scoped() : state(node.before), node.second != 0U ? state(node.second) : nil, state(index + 1U), survey_of(site.fields));
            apply(index + 1U);
        });
        std::ranges::for_each(taking, [&](Surface_cut& cut) { std::ranges::for_each(live_at(cut.at), [&](std::size_t surface) { cut.tiles[key].emplace(surface, state(surface)); }); });
        return state(count);
    }

    // --- [TILES]

    auto blend_seam(const Tile& tile, std::uint32_t axis, std::uint32_t row, const auto& make) -> id<MTLBuffer> {
        const id<MTLBuffer> own = make(tile, 0U);
        const auto& seam = cuts[axis];
        const auto first = axis == 0U ? tile.first.x : tile.first.y;
        const auto end = std::min(first + (axis == 0U ? tile.width : tile.height), seam.extent.x);
        const Tile strip{.first = tile.first, .width = axis == 0U ? end - first : tile.width, .height = axis == 0U ? tile.height : end - first, .lattice = tile.lattice};
        std::ranges::for_each(seam.path != nil && first < end ? std::optional{strip} : std::nullopt, [&](const Tile& closed) {
            auto settings = region(closed, {.x = 0U, .y = row});
            settings.axis = axis;
            settings.cut = seam.extent;
            enqueue(pass({.name = "material_closed"}, closed, {}, {{0U, seam.path}, {4U, own}, {5U, make(closed, 1U)}}, settings));
        });
        return own;
    }

    auto blend_horizontal_seam(const Tile& tile, std::uint32_t row, std::size_t count) -> id<MTLBuffer> {
        return blend_seam(tile, 0U, row, [&](const Tile& strip, std::uint32_t column) { return encode_stages(strip, {.x = column, .y = row}, count); });
    }

    auto bake_tile(const Tile& tile, std::size_t count) -> id<MTLBuffer> {
        return blend_seam(tile, 1U, 0U, [&](const Tile& strip, std::uint32_t row) { return blend_horizontal_seam(strip, row, count); });
    }

    auto find_seam(std::uint32_t axis, metal_grid_origin cut) -> void {
        const auto count = std::size_t{cut.x} * cut.y;
        const auto strip = axis == 0U ? simd_long2{cut.x, cut.y} : simd_long2{cut.y, cut.x};
        const id<MTLBuffer> costs = storing.room<float>(count);
        const id<MTLBuffer> moves = storing.room<std::byte>(count);
        const id<MTLBuffer> path = storing.room<float>(cut.y);
        auto settings = region({});
        settings.axis = axis;
        settings.cut = cut;
        settings.margin = static_cast<std::uint32_t>(std::ceil(feather));
        std::ranges::for_each(tiles_in(Window{.size = strip}, strip, side), [&](const Tile& tile) {
            const auto every = nodes().size();
            const id<MTLBuffer> own = blend_horizontal_seam(tile, 0U, every);
            const id<MTLBuffer> continuation = axis == 0U ? encode_stages(tile, {.x = 1U}, every) : blend_horizontal_seam(tile, 1U, every);
            auto placed = settings;
            placed.first = tile.first;
            enqueue(pass({.name = "material_difference"}, tile, {}, {{3U, own}, {4U, continuation}, {5U, costs}}, placed));
        });
        const auto stepped = [&](const char* kernel, std::uint32_t threads, id<MTLBuffer> held) {
            std::ranges::for_each(std::views::indices((cut.y + material_cut_rows - 1U) / material_cut_rows), [&](std::uint32_t step) {
                auto window = settings;
                window.first.y = step * material_cut_rows;
                window.extent.y = std::min<std::uint32_t>(material_cut_rows, cut.y - window.first.y);
                auto traced = pass({.name = kernel}, {.width = threads, .height = 1U}, {}, {{0U, path}, {3U, held}, {4U, moves}, {5U, costs}}, window);
                traced.group = MTLSizeMake(threads, 1U, 1U);
                traced.partition = graphics::scheduling::Collective{};
                enqueue(traced);
            });
        };
        stepped("material_cut", cut.x, storing.room<float>(2UZ * cut.x));
        stepped("material_cut_traced", 1U, storing.room<std::uint32_t>(1U));
        cuts[axis] = {.path = path, .extent = cut};
    }

    auto seam_extents() const -> std::array<metal_grid_origin, 2U> {
        const auto narrowest = 2U * static_cast<std::uint32_t>(std::ceil(feather)) + seam_clearance;
        const auto columns = [&](metal_wrap_mode_code wrap, std::uint32_t length) {
            const auto most = std::min<std::uint32_t>(material_cut_columns, length / 2U);
            const auto stated = bounds.overlap / bounds.placement.texel;
            const bool closes = wrap == metal_wrap_mode_code_periodic && stated > 0.0F && bounds.positions == nullptr && most >= narrowest;
            return closes ? std::max(narrowest, static_cast<std::uint32_t>(std::min(stated, static_cast<float>(most)))) : 0U;
        };
        const auto height = columns(bounds.down, bounds.height);
        return {metal_grid_origin{.x = columns(bounds.across, bounds.width), .y = bounds.height + height}, metal_grid_origin{.x = height, .y = bounds.width}};
    }

    // --- [RELIEF_REQUESTS]

    auto search_of(Relief_exposure stated) const -> Relief_exposure {
        const auto reach = exposure_radius_fraction * std::min(domain.texel_size.x * static_cast<float>(raster.width), domain.texel_size.y * static_cast<float>(raster.height));
        return {
            .radius = stated.radius > 0.0F ? stated.radius : reach,
            .slices = stated.slices > 0U ? stated.slices : relief_directions,
            .steps = stated.steps > 0U ? std::max(2U, stated.steps) : relief_directions
        };
    }

    auto search_of(const Relief_requests& requests, const material_field& field) const -> Relief_exposure {
        auto search = requests.search;
        search.radius = field.radius;
        return search_of(search);
    }

    auto requests_of(const Relief_survey& survey) const -> Relief_requests {
        const auto process = [](const material_weathering& exposure) static {
            const material_wash wash{
                .property = material_property_deposit,
                .slope = {.drift = exposure.weather.drift, .radius = exposure.weather.scale},
                .path = {.distance = exposure.run, .decay = exposure.reach > 0.0F ? exposure.reach : exposure.run, .carried = transport_code_highest}
            };
            return Relief_requests{
                .search = exposure.sky,
                .opens = true,
                .weathering = exposure.weather.mobility > 0.0F ? std::optional{exposure.weather} : std::nullopt,
                .wash = exposure.run > 0.0F ? std::optional{wash} : std::nullopt,
                .finest = exposure.finest
            };
        };
        const auto stated = [&] {
            const auto& given = environment.given;
            return Relief_requests{
                .supplied = given,
                .search = environment.exposure.value_or(Relief_exposure{}),
                .opens = given.sky == nullptr && environment.exposure,
                .weathering = given.ground == nullptr ? environment.weathering : std::nullopt,
                .wash = environment.wash,
                .grouping = given.regions == nullptr ? environment.grouping : std::nullopt,
                .finest = given.curvature == nullptr ? environment.finest : 0.0F
            };
        };
        return survey.exposure ? process(*survey.exposure) : survey.external ? stated() : Relief_requests{};
    }

    static auto reads_heights(const Relief_requests& requests, const Relief_survey& survey) -> bool {
        return requests.opens || requests.finest > 0.0F || requests.weathering || requests.wash || !survey.fields.empty() || requests.supplied.ground != nullptr;
    }

    // --- [RELIEF_WINDOWS]

    auto support_of(const Relief_survey& survey) const -> Support {
        const auto texel = domain.texel_size.x;
        const auto requests = requests_of(survey);
        const auto washed = [&](const material_wash& wash) {
            const auto slope = disc_support(wash.slope.radius, texel);
            return Support{.margin = static_cast<long>(std::ceil(std::abs(wash.path.distance) / texel)) + slope.margin + 2L, .level = slope.level};
        };
        const auto stated = Support{}
                                .joined(requests.opens ? horizon_support(search_of(requests.search), texel) : Support{})
                                .joined(requests.finest > 0.0F ? disc_support(std::ldexp(requests.finest, material_shape_octaves * (material_shape_scales - 1)), texel) : Support{})
                                .joined(requests.wash.transform(washed).value_or(Support{}));
        return std::ranges::fold_left(survey.fields, stated, [&](Support held, const material_field& field) {
            return held.joined(field.kind == material_field_kind_cavity ? horizon_support(search_of(requests, field), texel) : disc_support(field.radius, texel));
        });
    }

    auto window_over(const Relief_survey& survey, const Window& need) const -> Window {
        const auto [margin, level] = support_of(survey);
        const bool whole = requests_of(survey).whole();
        const auto axis = [&](int at, metal_wrap_mode_code wrap) {
            const auto length = extent[at];
            const auto block = 1L << level;
            const auto begin = floor_of(need.first[at] - margin, block);
            const auto end = floor_of(need.end()[at] + margin + block - 1L, block);
            const bool closes = wrap == metal_wrap_mode_code_periodic;
            const std::pair inside{closes ? begin : std::max(begin, 0L), closes ? end : std::min(end, length)};
            return whole || length % block != 0L || inside.second - inside.first >= length ? std::pair{0L, length} : std::pair{inside.first, inside.second - inside.first};
        };
        const auto [left, width] = axis(0, domain.across);
        const auto [top, height] = axis(1, domain.down);
        return {.first = {left, top}, .size = {width, height}};
    }

    auto covers(const Relief_survey& survey, const Window& need) const -> bool {
        const auto axis = [&](int at) { return spans(survey.mapped, at, extent) || (survey.covered->first[at] <= need.first[at] && need.end()[at] <= survey.covered->end()[at]); };
        return survey.covered && axis(0) && axis(1);
    }

    auto needs_of(const Window& window, std::size_t count) -> std::map<std::size_t, Window> {
        std::map<std::size_t, Window> needs{};
        const auto require = [&](std::size_t before, const Window& need) {
            const auto sites = std::views::concat(std::views::single(0UZ), upstream_stages(before) | std::views::transform([](std::size_t index) static { return index + 1U; }));
            std::ranges::for_each(sites, [&](std::size_t surface) {
                const auto found = stage_surveys[surface].each();
                std::ranges::for_each(found | std::views::join, [&](std::size_t survey) {
                    const auto [held, fresh] = needs.try_emplace(survey, need);
                    held->second = fresh ? need : held->second.joined(need);
                });
            });
        };
        require(count, window);
        std::ranges::for_each(std::views::indices(relief_surveys.size()) | std::views::reverse | std::views::filter([&](std::size_t survey) { return needs.contains(survey); }),
            [&](std::size_t survey) { require(relief_surveys[survey].source, window_over(relief_surveys[survey], needs.at(survey))); });
        return needs;
    }

    // --- [RELIEF_STEPS]

    auto survey_steps(std::size_t index, const Window& need) -> std::vector<Step> {
        const auto over = window_over(relief_surveys[index], need);
        const auto source = relief_surveys[index].source;
        std::vector<Step> made{};
        made.push_back({.run = [=, this] { begin_survey(index, over); }});
        made.append_range(window_steps(over, source, [=, this](const Window& part) { form(forming_output(index), over.first, part, source); }));
        made.push_back({.run = [=, this] { finish_survey(index, over, need); }});
        return made;
    }

    auto measuring_steps(const Window& window, std::size_t count) -> std::vector<Step> {
        const auto needs = needs_of(window, count);
        return needs
               | std::views::filter([&](const auto& entry) { return !covers(relief_surveys[entry.first], entry.second); })
               | std::views::transform([&](const auto& entry) { return survey_steps(entry.first, entry.second); })
               | std::views::join
               | std::ranges::to<std::vector>();
    }

    auto begin_survey(std::size_t index, const Window& over) -> void {
        auto& survey = relief_surveys[index];
        const auto requests = requests_of(survey);
        survey.around.reset();
        survey.derived.clear();
        survey.covered.reset();
        survey.mapped = over;
        const auto full = static_cast<std::size_t>(std::bit_width(static_cast<std::size_t>(simd_reduce_max(over.size))));
        const auto levels = requests.whole() ? full : std::min(full, static_cast<std::size_t>(support_of(survey).level) + 1U);
        const auto size = MTLSizeMake(static_cast<std::size_t>(over.size.x), static_cast<std::size_t>(over.size.y), 1U);
        std::ranges::for_each(stage_buffers, [](Stage_buffers& stage) static { stage.controls = nil; });
        const id<MTLTexture> heights = reads_heights(requests, survey) ? storing.image({.format = MTLPixelFormatR32Float, .extent = size, .levels = levels}) : nil;
        forming[index] = {
            .heights = heights,
            .relief = levels_of(heights, 0U),
            .taken = requests.wash ? image(requests.wash->lane == 0U ? MTLPixelFormatR32Float : MTLPixelFormatRGBA32Float, over.size) : nil,
            .divided = requests.grouping ? image(MTLPixelFormatRGBA32Float, over.size) : nil
        };
    }

    auto forming_output(std::size_t index) const -> Output {
        const auto& held = forming.at(index);
        const auto requests = requests_of(relief_surveys[index]);
        const std::array formed{
            material_plane{.texture = (__bridge void*)held.relief, .property = material_property_coat_height},
            material_plane{.texture = (__bridge void*)held.taken, .property = requests.wash ? requests.wash->property : material_property_base},
            material_plane{.texture = (__bridge void*)held.divided, .property = requests.grouping ? requests.grouping->property : material_property_base}
        };
        return Output{formed | std::views::filter([](const material_plane& plane) static { return plane.texture != nullptr; }) | std::ranges::to<std::vector>()};
    }

    auto finish_survey(std::size_t index, const Window& over, const Window& need) -> void {
        auto& survey = relief_surveys[index];
        const auto requests = requests_of(survey);
        const auto& given = requests.supplied;
        const auto [heights, relief, taken, divided] = std::exchange(forming[index], {});
        const auto measured = domain_over(over);
        std::ranges::for_each(std::views::iota(1UZ, heights != nil ? heights.mipmapLevelCount : 1UZ), [&](std::size_t level) {
            const id<MTLTexture> coarse = levels_of(heights, level);
            dispatch("relief_statistics", MTLSizeMake(coarse.width, coarse.height, 1U), {coarse, levels_of(heights, level - 1U)}, {{.slot = 0U, .value = bytes(Relief_level{})}});
        });
        const id<MTLTexture> sky = requests.opens ? measure_sky(heights, search_of(requests.search), over, need) : borrowed(given.sky);
        std::ranges::for_each(survey.fields, [&](const material_field& field) {
            const auto opening = [&] {
                const auto search = search_of(requests, field);
                return requests.opens && std::is_eq(search.radius <=> search_of(requests.search).radius) ? sky : measure_sky(heights, search, over, need);
            };
            const id<MTLTexture> mapped = field.kind == material_field_kind_cavity ? opening() : measure_curvature(heights, field.radius, over, need);
            survey.derived.push_back({.kind = field.kind, .radius = field.radius, .texture = mapped});
        });
        const auto grouping = [&](const material_grouping& rule) {
            return render_regions(
                label_regions(divided, {.low = rule.low, .high = rule.high, .step = rule.step, .channel = rule.lane, .diagonal = rule.diagonal, .capacity = rule.capacity}), {}, nil, nil);
        };
        const auto [ground, runoff] = requests.weathering ? erode(heights, sky, *requests.weathering) : Erosion_maps{.ground = borrowed(given.ground), .runoff = borrowed(given.runoff)};
        const auto bit = [](std::uint32_t slot, bool measures) static { return static_cast<std::uint32_t>(measures) << slot; };
        const Exposure_maps found{
            .sky = sky,
            .curvature = borrowed(given.curvature),
            .ground = ground,
            .runoff = given.runoff != nullptr ? borrowed(given.runoff) : runoff,
            .regions = requests.grouping ? grouping(*requests.grouping) : borrowed(given.regions),
            .heights = requests.finest > 0.0F || ground != nil ? heights : nil,
            .washed = requests.wash ? transport(heights, taken, *requests.wash, measured) : nil,
            .finest = requests.finest,
            .lane = requests.wash ? requests.wash->lane : 0U,
            .windowed = bit(material_surrounding_sky, requests.opens) | bit(material_surrounding_heights, true) | bit(material_surrounding_washed, true)
        };
        const bool stated = found.sky != nil || found.curvature != nil || found.runoff != nil || found.regions != nil;
        survey.around = stated || found.ground != nil || requests.finest > 0.0F || requests.wash ? std::optional{found} : std::nullopt;
        survey.covered = need;
    }

    // --- [RELIEF_MEASUREMENT]

    auto integrate_normals(id<MTLTexture> normals) -> id<MTLTexture> {
        std::vector rises{dispatch_relief("relief_rises", {image(MTLPixelFormatRG32Float, raster.width, raster.height), normals})};
        std::ranges::for_each(std::views::indices(std::bit_width(std::max(raster.width, raster.height) - 1U)), [&](auto) {
            const id<MTLTexture> finer = rises.back();
            rises.push_back(dispatch_relief("relief_rises_reduced", {image(MTLPixelFormatRG32Float, (finer.width + 1U) / 2U, (finer.height + 1U) / 2U), finer}));
        });
        const auto solved = std::ranges::fold_left(rises | std::views::reverse, id<MTLTexture>{nil}, [&](id<MTLTexture> _Nullable coarse, id<MTLTexture> rise) {
            return dispatch_relief("relief_heights", {image(MTLPixelFormatR32Float, rise.width, rise.height), rise, coarse});
        });
        const auto settings = environment.relaxation.value_or(usual_relaxation);
        return std::ranges::fold_left(std::views::indices(settings.passes), solved, [&](id<MTLTexture> held, auto) {
            return dispatch_relief("relief_relaxation", {image(MTLPixelFormatR32Float, raster.width, raster.height), rises.front(), held}, settings);
        });
    }

    auto interior(const Window& over, const Window& need) const -> std::pair<MTLSize, MTLSize> {
        const auto axis = [&](int at) {
            const bool whole = spans(over, at, extent);
            return std::pair{static_cast<std::size_t>(whole ? 0L : need.first[at] - over.first[at]), static_cast<std::size_t>(whole ? extent[at] : need.size[at])};
        };
        const auto [left, width] = axis(0);
        const auto [top, height] = axis(1);
        return {MTLSizeMake(left, top, 0U), MTLSizeMake(width, height, 1U)};
    }

    auto place_in_domain(const Window& over) const -> metal_grid_origin {
        return {.x = static_cast<std::uint32_t>(remainder_of(over.first.x, extent.x)), .y = static_cast<std::uint32_t>(remainder_of(over.first.y, extent.y))};
    }

    auto measure_sky(id<MTLTexture> relief, const Relief_exposure& search, const Window& over, const Window& need) -> id<MTLTexture> {
        const auto mesh = borrowed(environment.given.mesh);
        const auto distance = std::min(static_cast<double>(relief_side), static_cast<double>(search.radius) / static_cast<double>(simd_reduce_min(domain.texel_size)));
        const auto spacing = std::log2(std::max(1.0, distance)) / (search.steps - 1U);
        const auto refinements = std::min<double>(std::numeric_limits<float>::digits, std::ceil(std::log2(std::max(1.0, distance * spacing * std::numbers::ln2))));
        const auto samples = distance < 1.0 ? 0.0 : search.steps + 2.0 * refinements;
        const auto sky = image(MTLPixelFormatRGBA16Float, over.size);
        const auto [origin, grid] = interior(over, need);
        dispatch(mesh != nil ? "material_sky" : "relief_exposure",
            grid,
            {sky, relief, mesh},
            {{.slot = 0U, .value = bytes(search)}, {.slot = 1U, .value = bytes(domain_over(over))}, {.slot = 2U, .value = bytes(place_in_domain(over))}},
            search.slices * (1.0 + 2.0 * samples),
            origin);
        return sky;
    }

    auto measure_curvature(id<MTLTexture> relief, float radius, const Window& over, const Window& need) -> id<MTLTexture> {
        const auto mesh = borrowed(environment.given.mesh);
        const auto curvature = image(MTLPixelFormatRGBA32Float, over.size);
        const auto [origin, grid] = interior(over, need);
        dispatch(mesh != nil ? "material_curvature" : "relief_curvature",
            grid,
            {curvature, relief, mesh},
            {{.slot = 0U, .value = bytes(Relief_curvature{.radius = radius})}, {.slot = 1U, .value = bytes(domain_over(over))}, {.slot = 2U, .value = bytes(place_in_domain(over))}},
            1.0,
            origin);
        return curvature;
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
        const auto& given = environment.given;
        auto maps = environment.outline ? map_outline(*environment.outline) : Placement_maps{};
        maps.relief = given.relief != nullptr ? borrowed(given.relief) : given.normals != nullptr ? integrate_normals(borrowed(given.normals)) : nil;
        placement = maps;
    }

    // --- [WEATHER]

    auto erode(id<MTLTexture> relief, id<MTLTexture> _Nullable sky, const Relief_weathering& stated) -> Erosion_maps {
        const auto mesh = borrowed(environment.given.mesh);
        const id<MTLTexture> hardness = borrowed(environment.given.hardness);
        const id<MTLTexture> supply = borrowed(environment.given.supply);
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
        const auto spread = [&](std::size_t level) {
            const auto ratio = [level](std::size_t length) { return static_cast<float>(length) / static_cast<float>(std::max(1UZ, length >> level)); };
            return Relief_domain{.texel_size = {domain.texel_size.x * ratio(raster.width), domain.texel_size.y * ratio(raster.height)}, .across = domain.across, .down = domain.down};
        };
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

    auto transport(id<MTLTexture> relief, id<MTLTexture> taken, const material_wash& wash, const Relief_domain& measured) -> id<MTLTexture> {
        constexpr auto sources = std::size_t{relief_planes};
        const id<MTLTexture> flow = dispatch_relief("relief_downslope", {image(MTLPixelFormatRG16Float, relief.width, relief.height), relief}, wash.slope, measured);
        std::vector<id<MTLTexture> _Nullable> textures(2U * sources + 1U, nil);
        textures[0] = image(taken.pixelFormat, relief.width, relief.height);
        textures[sources] = taken;
        textures[2U * sources] = flow;
        auto path = wash.path;
        path.channel = wash.lane;
        path.steps = path.steps > 0U ? path.steps : relief_directions;
        return dispatch_relief("relief_transport", std::move(textures), path, measured);
    }

    // --- [SURVEYS]

    auto plan_surveys() -> void {
        const auto add_survey = [&](Relief_survey survey) -> std::size_t {
            const auto found = std::ranges::find_if(
                relief_surveys, [&](const Relief_survey& held) { return Relief_survey{.source = held.source, .external = held.external, .exposure = held.exposure}.answers(survey); });
            const auto added = [&] {
                relief_surveys.push_back(std::move(survey));
                return relief_surveys.size() - 1U;
            };
            return found == relief_surveys.end() ? added() : static_cast<std::size_t>(found - relief_surveys.begin());
        };
        const auto& surfaces = program->surfaces;
        const auto external = [&](std::size_t at) -> std::optional<std::size_t> { return at == surfaces.formed ? std::optional{add_survey({.source = at, .external = true})} : std::nullopt; };
        const auto reads_relief = [](const material_varying& control) static { return control.field.kind == material_field_kind_cavity || control.field.kind == material_field_kind_curvature; };
        stage_surveys.assign(surfaces.nodes.size() + 1U, {});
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
                    [&](const material_field& field) { fields.push_back({.kind = field.kind, .radius = field.radius}); });
            });
            site.output = external(at);
            history[at] = site.output.or_else([&] { return node.second == 0U || inherited == history[node.second] ? inherited : std::nullopt; });
        });
    }

    auto open_program() -> void {
        branches.clear();
        value_size = std::ranges::fold_left(nodes(), 0UZ, [](std::size_t held, const Node& node) static { return std::max(held, varying_words(node.varying) * sizeof(std::uint32_t)); });
        stage_buffers.assign_range(nodes() | std::views::transform([this](const Node& node) { return Stage_buffers{.record = storing.copy(node.record)}; }));
        relief_surveys.clear();
        plan_surveys();
    }

    // --- [OUTPUT]

    auto write_rows(const Tile& tile, id<MTLBuffer> state, id<MTLTexture> rows, std::uint32_t mask, bool whole, metal_grid_origin source, std::uint32_t reduction) -> void {
        auto settings = region(tile, source);
        settings.rows = mask;
        settings.whole = whole ? 1U : 0U;
        settings.words = reduction;
        const auto samples = reduction * reduction;
        const auto step = side / reduction;
        const id<MTLBuffer> partials = samples > material_reduction_texels ? scratch_buffer("reduced area " + std::to_string(reduction), sizeof(Material_area) * step * step) : nil;
        std::ranges::for_each(std::views::indices((samples + material_reduction_texels - 1U) / material_reduction_texels), [&](std::uint32_t index) {
            auto window = settings;
            window.word = index * material_reduction_texels;
            auto writing = pass({.name = reduction > 1U ? "material_reduce" : "material_rows"}, tile, {rows, borrowed(bounds.positions)}, {{3U, state}, {4U, partials}}, window);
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
        settings.lanes = program->library->lanes(plane.property);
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
            {.slot = 3U, .value = bytes(bounds.padding * bounds.padding)}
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

    auto row_tiles(std::uint32_t mask, std::uint32_t step) -> id<MTLTexture> {
        const std::pair key{mask, step};
        const auto found = row_scratch.find(key);
        const auto made = [&] { return storing.image({.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(step, step, 1U), .slices = static_cast<std::size_t>(std::popcount(mask))}); };
        return found != row_scratch.end() ? found->second : row_scratch.emplace(key, made()).first->second;
    }

    auto form(const Output& output, simd_long2 base, const Window& part, std::size_t count) -> void {
        const auto mask = std::ranges::fold_left(output.planes, 0U, [](std::uint32_t held, const material_plane& plane) static { return held | property_rows(plane.property); });
        const auto reduction = output.reduction;
        const auto step = side / reduction;
        const id<MTLTexture> rows = mask != 0U ? row_tiles(mask, step) : nil;
        std::ranges::for_each(tiles_in(part, extent, static_cast<long>(step) * reduction), [&](const Tile& source) {
            const auto place = (source.lattice - base) / static_cast<long>(reduction);
            const Tile tile{.first = {.x = static_cast<std::uint32_t>(place.x), .y = static_cast<std::uint32_t>(place.y)}, .width = source.width / reduction, .height = source.height / reduction};
            const id<MTLBuffer> state = bake_tile(source, count);
            std::ranges::for_each(filled(output.rows), [&](id<MTLTexture> held) { write_rows(tile, state, held, output.row_mask, true, source.first, reduction); });
            std::ranges::for_each(filled(rows), [&](id<MTLTexture> held) { write_rows(tile, state, held, mask, false, source.first, reduction); });
            std::ranges::for_each(output.planes, [&](const material_plane& plane) { export_plane(tile, plane, rows, mask); });
        });
    }

    // --- [STEPS]

    auto prepend(std::vector<Step> added) -> void { steps.insert(steps.begin(), std::make_move_iterator(added.begin()), std::make_move_iterator(added.end())); }

    auto window_steps(const Window& window, std::size_t count, const std::function<void(const Window&)>& work) -> std::vector<Step> {
        return parts_of(window, plan.part) | std::views::transform([&](const Window& part) {
            return Step{.kind = Step_kind::expansion, .run = [=, this] {
                            auto made = measuring_steps(part, count);
                            made.append_range(parts_of(part, {largest_part, largest_part}) | std::views::transform([&](const Window& piece) { return Step{.run = std::bind_front(work, piece)}; }));
                            prepend(std::move(made));
                        }};
        }) | std::ranges::to<std::vector>();
    }

    auto preparing_steps() -> std::vector<Step> {
        std::vector<Step> made{};
        const auto added = [&](bool due, std::function<void()> run) { made.insert(made.end(), due ? 1U : 0U, Step{.run = std::move(run)}); };
        added(!placement, [this] { prepare_placement(); });
        const auto seams = seamed ? std::array<metal_grid_origin, 2U>{} : seam_extents();
        std::ranges::for_each(std::views::indices(std::uint32_t{seams.size()}), [&](std::uint32_t axis) { added(seams[axis].x > 0U, [=, this] { find_seam(axis, seams[axis]); }); });
        made.push_back({.kind = Step_kind::expansion, .run = [this] { seamed = surveyed = true; }});
        const Window all{.size = extent};
        std::ranges::for_each(std::views::indices(relief_surveys.size()), [&](std::size_t index) {
            const auto& survey = relief_surveys[index];
            made.append_range(requests_of(survey).whole() && !covers(survey, all) ? survey_steps(index, all) : std::vector<Step>{});
        });
        return made;
    }

    auto queue(const Window& window, const std::function<void(const Window&)>& work, std::vector<Step> closing = {}) -> void {
        const auto ended = [this] {
            steps.push_back({.kind = Step_kind::end, .run = [this] {
                                 parts_done += 1.0;
                                 steps_done = 0.0;
                             }});
        };
        steps.assign_range(preparing_steps());
        ended();
        const auto pieces = window_steps(window, nodes().size(), work);
        std::ranges::for_each(pieces, [&](const Step& piece) {
            steps.push_back(piece);
            ended();
        });
        steps.append_range(closing);
        ended();
        parts_done = 0.0;
        steps_done = 0.0;
        parts_queued = static_cast<double>(pieces.size()) + 2.0;
    }

    auto next() -> std::expected<void, Failure> {
        bool worked = false;
        return repeated([&] { return !steps.empty() && (!worked || steps.front().kind == Step_kind::end); },
            [&] {
                const auto step = std::move(steps.front());
                steps.pop_front();
                const bool works = step.kind == Step_kind::work;
                worked = worked || works;
                steps_done += works ? 1.0 : 0.0;
                step.run();
                return storing.outcome;
            });
    }

    auto run_all() -> std::expected<void, Failure> {
        return repeated([this] { return !steps.empty(); }, [this] { return next(); });
    }

    auto share_done() const -> double {
        const auto left = static_cast<double>(std::ranges::find(steps, Step_kind::end, &Step::kind) - steps.begin());
        return steps.empty() ? 1.0 : (parts_done + steps_done / std::max(steps_done + left, 1.0)) / parts_queued;
    }

    // --- [MEMORY]

    auto side_for(std::uint32_t reduction) const -> std::uint32_t {
        const auto copies = bounds.overlap > 0.0F ? 4U : 1U;
        const auto live = std::ranges::max(program->slots) + 1U;
        const auto exposure = std::ranges::contains(nodes(), weathering_stage, &Node::stage) ? state_size : 0U;
        const auto per_texel = std::max(copies * live * state_size + exposure + value_size + share_size, 1UZ);
        const auto room = std::min(surface_share * budget, static_cast<double>(storing.device.maxBufferLength));
        const auto available = std::sqrt(room / static_cast<double>(per_texel));
        const auto requested = std::max(reduction, std::bit_ceil(std::min(largest_tile, std::max(bounds.width, bounds.height))));
        const auto permitted = static_cast<std::uint32_t>(std::clamp(available, 1.0, static_cast<double>(requested)));
        return std::min(permitted, std::max(reduction, std::bit_floor(permitted)));
    }

    auto surface_bytes(std::uint32_t across) const -> double {
        const auto copies = bounds.overlap > 0.0F ? 4.0 : 1.0;
        const auto live = static_cast<double>(std::ranges::max(program->slots) + 1U);
        return static_cast<double>(across) * across * (copies * live * static_cast<double>(state_size) + static_cast<double>(value_size + share_size + sizeof(material_texel)));
    }

    auto placement_bytes() const -> std::pair<double, double> {
        constexpr auto drawn = 3.0 * sizeof(simd_float4) + sizeof(simd_uint2);
        constexpr auto drawing = 13.0 * sizeof(std::uint16_t) + 2.0 * sizeof(std::uint32_t) + (sizeof(Region_piece) + sizeof(Region)) / static_cast<double>(texels_per_region);
        constexpr auto integrating = pyramid_share * (sizeof(simd_float2) + sizeof(float)) + sizeof(float);
        const auto texels = Window{.size = extent}.texels();
        const bool raised = environment.given.relief == nullptr && environment.given.normals != nullptr;
        return {texels * ((environment.outline ? drawn : 0.0) + (raised ? sizeof(float) : 0.0)), texels * std::max(environment.outline ? drawing : 0.0, raised ? integrating : 0.0)};
    }

    auto survey_bytes(const Relief_survey& survey, const Window& over) const -> std::pair<double, double> {
        constexpr auto sky = 4.0 * sizeof(std::uint16_t);
        const auto requests = requests_of(survey);
        const auto scaled = [&](const Relief_weathering& weather) { return std::max(1.0, static_cast<double>(weather.scale / domain.texel_size.x)); };
        const auto coarse = requests.weathering.transform([&](const Relief_weathering& weather) { return 1.0 / std::exp2(2.0 * std::floor(std::log2(scaled(weather)))); }).value_or(0.0);
        const auto lanes = requests.wash.transform([](const material_wash& wash) static { return wash.lane == 0U ? sizeof(float) : sizeof(simd_float4); }).value_or(0U);
        const auto heights = reads_heights(requests, survey) ? pyramid_share * sizeof(float) : 0.0;
        const auto fields =
            std::ranges::fold_left(survey.fields, 0.0, [&](double held, const material_field& field) { return held + (field.kind == material_field_kind_cavity ? sky : sizeof(simd_float4)); });
        const auto erosion = coarse * pyramid_share * (2.0 * sizeof(simd_float4) + sky + sizeof(std::uint16_t));
        const auto grouped = requests.grouping ? sizeof(simd_float4) + sizeof(std::uint32_t) + (sizeof(Region_piece) + sizeof(Region)) / static_cast<double>(texels_per_region) : 0.0;
        const bool keeps = requests.finest > 0.0F || requests.weathering || requests.supplied.ground != nullptr;
        const auto held = (keeps ? heights : 0.0) + (requests.opens ? sky : 0.0) + fields + static_cast<double>(lanes)
                          + (requests.weathering ? sizeof(simd_float4) + coarse * sizeof(std::uint32_t) : 0.0) + (requests.grouping ? sizeof(std::uint32_t) : 0.0);
        const auto working = (keeps ? 0.0 : heights) + static_cast<double>(lanes) + (lanes > 0U ? sizeof(std::uint32_t) : 0.0) + std::max(erosion, grouped);
        return {over.texels() * held, over.texels() * working};
    }

    auto plan_memory(std::uint32_t across) -> Memory_plan {
        const Window all{.size = extent};
        const auto combined = [](std::pair<double, double> held, std::pair<double, double> next) static { return std::pair{held.first + next.first, std::max(held.second, next.second)}; };
        const auto locals = [&](simd_long2 size) {
            const Window centered{.first = (extent - size) / 2L, .size = size};
            return std::ranges::fold_left(needs_of(centered, nodes().size()), std::pair{0.0, 0.0}, [&](std::pair<double, double> held, const auto& entry) {
                const auto& survey = relief_surveys[entry.first];
                return requests_of(survey).whole() ? held : combined(held, survey_bytes(survey, window_over(survey, entry.second)));
            });
        };
        const auto kept_whole = std::ranges::fold_left(relief_surveys, placement_bytes(), [&](std::pair<double, double> held, const Relief_survey& survey) {
            return requests_of(survey).whole() ? combined(held, survey_bytes(survey, all)) : held;
        });
        const auto total = [&](simd_long2 size) {
            const auto [held, working] = combined(kept_whole, locals(size));
            return surface_bytes(across) + held + working;
        };
        const auto sides = std::ranges::fold_left(std::views::indices(std::numeric_limits<std::uint32_t>::digits), std::vector{extent}, [](std::vector<simd_long2> held, auto) static {
            const auto last = held.back();
            const auto halved = last.x >= last.y ? simd_long2{(last.x + 1L) / 2L, last.y} : simd_long2{last.x, (last.y + 1L) / 2L};
            held.insert(held.end(), simd_reduce_max(last) > long{largest_tile} ? 1U : 0U, halved);
            return held;
        });
        const auto smallest = std::ranges::min(sides | std::views::transform(total));
        const auto fitting = std::ranges::find_if(sides, [&](simd_long2 size) { return total(size) <= budget; });
        const auto part = fitting != sides.end() ? *fitting : *std::ranges::min_element(sides, {}, total);
        return {.part = part, .peak = total(part), .least = smallest};
    }

    auto cost() const -> material_cost {
        auto& pipelines = program->library->machine->pipelines();
        const auto count = parts_of(Window{.size = extent}, plan.part).size();
        const auto estimate = [](const Timing& timing, double texels) static { return timing.read().estimate(texels); };
        const auto formed = [&](std::size_t surface, double texels) {
            const auto placed = pipelines.known({.name = "material_placed"}).transform([&](const auto& pipeline) { return estimate(*pipeline.timing(), texels); });
            return std::ranges::fold_left(
                branches.at(surface), placed.value_or(std::numeric_limits<double>::infinity()), [&](double held, std::size_t index) { return held + estimate(*program->timings[index], texels); });
        };
        const Window all{.size = extent};
        const Window centered{.first = (extent - plan.part) / 2L, .size = plan.part};
        const auto seconds = std::ranges::fold_left(relief_surveys, formed(nodes().size(), all.texels()), [&](double held, const Relief_survey& survey) {
            const auto texels = requests_of(survey).whole() ? all.texels() : static_cast<double>(count) * window_over(survey, centered).texels();
            return held + formed(survey.source, texels);
        });
        return {
            .bytes = static_cast<std::uint64_t>(plan.peak),
            .least = static_cast<std::uint64_t>(plan.least),
            .seconds = std::isfinite(seconds) ? seconds : std::numeric_limits<double>::quiet_NaN(),
            .parts = static_cast<std::uint32_t>(count)
        };
    }

    // --- [WINDOWS]

    static auto request_of(const material_window& window) -> std::vector<std::byte> {
        auto stated = std::as_bytes(viewed(window.planes, window.plane_count)) | std::ranges::to<std::vector>();
        stated.append_range(bytes(
            std::array{std::bit_cast<std::uint64_t>(window.rows), std::uint64_t{window.row_mask}, std::uint64_t{window.first.x}, std::uint64_t{window.first.y}, std::uint64_t{window.reduction}}));
        return stated;
    }

    auto resize(std::uint32_t reduction) -> void {
        const auto fitted = side_for(reduction);
        std::ranges::for_each(fitted != side ? std::optional{fitted} : std::nullopt, [this](std::uint32_t across) {
            side = across;
            tile_texels = std::size_t{across} * across;
            scratch.clear();
            row_scratch.clear();
            kept.clear();
        });
        plan = plan_memory(side);
    }

    auto keep_surfaces(const Window& source, std::uint32_t reduction) -> void {
        const std::array place{source.first.x, source.first.y, source.size.x, source.size.y, static_cast<long>(reduction)};
        const auto surfaces = std::ranges::fold_left(kept, 0UZ, [&](std::size_t held, const Surface_cut& cut) { return held + live_at(cut.at).size(); });
        const auto size = static_cast<double>(surfaces * state_size) * source.texels();
        const bool moved = std::exchange(kept_place, place) != place;
        std::ranges::for_each(kept | std::views::filter([=](const Surface_cut&) { return moved; }), [](Surface_cut& cut) static { cut.tiles.clear(); });
        std::erase_if(kept, [&](const Surface_cut&) { return size + plan.peak > budget; });
    }

    auto start(const material_window& window, std::vector<std::byte> stated) -> std::expected<void, Failure> {
        const Output output{window};
        const auto source = output.source();
        resize(output.reduction);
        keep_surfaces(source, output.reduction);
        const auto queued = [&] {
            const auto padded = padded_output(output);
            queue(source,
                [=, this](const Window& piece) {
                    keeping = true;
                    form(padded.formed, source.first, piece, nodes().size());
                    keeping = false;
                },
                {Step{.run = [=, this] { finish_window(output, padded); }}});
            request = std::move(stated);
        };
        return side < output.reduction ? failure(Cause::out_of_memory, "one source block exceeds the share of memory this raster may hold")
               : plan.peak > budget    ? failure(Cause::out_of_memory, std::format("the domain needs {:.0f} MB and its share of memory is {:.0f} MB", plan.least / 0x1p20, budget / 0x1p20))
                                       : contain([&] {
                                          queued();
                                          return storing.outcome;
                                         });
    }

    auto padded_output(const Output& output) -> Padded_output {
        const auto target = output.size();
        const auto colored = [](const material_plane& plane) static { return plane.property != material_property_coverage; };
        const bool pads = bounds.padding > 0U && bounds.positions != nullptr && std::ranges::any_of(output.planes, colored);
        const bool window = target.width != raster.width || target.height != raster.height;
        const auto made = [&] {
            Padded_output padded{.formed = output, .coverage = window ? image(MTLPixelFormatR32Float, target.width, target.height) : nil, .exports = {}, .pads = true};
            std::ranges::for_each(padded.formed.planes, [&](material_plane& plane) {
                const id<MTLTexture> own = borrowed(plane.texture);
                const id<MTLTexture> export_to = colored(plane) ? image(own.pixelFormat, target.width, target.height) : own;
                padded.exports.push_back(export_to);
                plane.texture = (__bridge void*)export_to;
            });
            std::ranges::for_each(filled(padded.coverage), [&](id<MTLTexture> mask) { padded.formed.planes.push_back({.texture = (__bridge void*)mask, .property = material_property_coverage}); });
            return padded;
        };
        return pads ? made() : Padded_output{.formed = output};
    }

    auto finish_window(const Output& output, const Padded_output& padded) -> void {
        const auto covered = [&] {
            constexpr MTLTextureSwizzleChannels channels{.alpha = MTLTextureSwizzleRed};
            return required(levels_of(padded.coverage, 0U, 1U, channels), nil, "the output window has no view of its chart coverage");
        };
        const auto donors = [&] { return padded.coverage != nil ? storing.kept(covered) : borrowed(bounds.positions); };
        std::ranges::for_each(padded.pads ? filled(donors()) : std::nullopt, [&](id<MTLTexture> positions) { pad_atlas(positions, output.planes, padded.exports); });
        kept.erase(kept.begin(), kept.empty() ? kept.begin() : std::prev(kept.end()));
        request.clear();
    }

    auto forget() -> void {
        steps.clear();
        request.clear();
        forming.clear();
        kept.clear();
        scratch.clear();
        row_scratch.clear();
        placement.reset();
        seamed = surveyed = keeping = false;
        storing.outcome = {};
        std::ranges::for_each(relief_surveys, [](Relief_survey& survey) static {
            survey.around.reset();
            survey.covered.reset();
            survey.derived.clear();
        });
    }

    auto scheduled(std::invocable auto work) -> std::expected<void, Failure> {
        Schedule schedule{*program->library->machine, program->library->queue, pace, program->backing};
        send = [&](const Pass& pass) { return schedule.run(pass); };
        return schedule.finish(std::move(work)).transform_error([&](Failure cause) {
            forget();
            return cause;
        });
    }

    auto begin(const material_window& window) -> std::expected<void, Failure>;

    auto advance(const material_window& window) -> std::expected<double, Failure> {
        return begin(window).and_then([&] { return scheduled([&] { return next(); }); }).transform([&] { return share_done(); });
    }

    auto write(const material_window& window) -> std::expected<void, Failure> {
        return begin(window).and_then([&] { return scheduled([&] { return run_all(); }); });
    }

    // --- [EDITING]

    auto edit(std::shared_ptr<const Program> stated) -> std::expected<void, Failure> {
        const auto same = [](const Node& held, const Node& wanted) static {
            return held.stage == wanted.stage && held.record == wanted.record && held.before == wanted.before && held.second == wanted.second
                   && std::ranges::equal(std::as_bytes(std::span{held.varying}), std::as_bytes(std::span{wanted.varying}));
        };
        const auto prior = std::exchange(program, std::move(stated));
        const auto& earlier = prior->surfaces;
        const auto& later = program->surfaces;
        const auto equal = static_cast<std::size_t>(std::ranges::mismatch(earlier.nodes, later.nodes, same).in1 - earlier.nodes.begin());
        const auto unchanged = earlier.formed == later.formed ? equal : std::min({equal, earlier.formed, later.formed});
        auto surveys = std::exchange(relief_surveys, {});
        steps.clear();
        request.clear();
        forming.clear();
        scratch.clear();
        open_program();
        std::ranges::for_each(relief_surveys | std::views::filter([&](const Relief_survey& survey) { return survey.source <= unchanged; }), [&](Relief_survey& survey) {
            const auto found = std::ranges::find_if(surveys, [&](const Relief_survey& held) { return held.answers(survey); });
            std::ranges::for_each(found != surveys.end() ? std::optional{std::move(*found)} : std::nullopt, [&](Relief_survey& held) { survey = std::move(held); });
        });
        std::erase_if(kept, [&](const Surface_cut& cut) { return cut.at > unchanged; });
        kept.insert(kept.end(), unchanged < later.nodes.size() && (kept.empty() || kept.back().at < unchanged) ? 1U : 0U, Surface_cut{.at = unchanged});
        seamed = surveyed = false;
        cuts = {};
        resize(1U);
        return storing.outcome;
    }
};

namespace {

// --- [VALIDATION]

auto window_of(const material_bake& bake) -> material_window {
    return {.planes = bake.planes, .plane_count = bake.plane_count, .rows = bake.rows, .row_mask = bake.row_mask, .first = bake.first, .reduction = bake.reduction};
}

auto validate_domain(const material_program& stated, const material_domain& domain, const material_environment& environment, float footprint) -> std::expected<void, Failure> {
    const auto& program = *stated.state;
    const auto& library = *program.library;
    const auto& [given, passes] = environment;
    const auto* const outline = passes.outline;
    const auto mesh = borrowed(given.mesh);
    const auto samples = Environment{environment}.samples();
    const std::array surfaces{borrowed(domain.positions)};
    const std::array labels{borrowed(domain.charts), borrowed(given.regions)};
    const auto absent = [](const auto& images) static { return std::ranges::all_of(images, [](id<MTLTexture> _Nullable image) static { return image == nil; }); };
    const auto readable = [&](const auto& images, MTLDataType kind) {
        return std::ranges::all_of(images,
            [&](id<MTLTexture> _Nullable image) { return image == nil || (image.width == domain.width && image.height == domain.height && library.accepts(image, MTLTextureUsageShaderRead, kind)); });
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
    const bool pictured = relief || !absent(samples) || !absent(surfaces) || !absent(labels);
    return graphics::scheduling::valid(
        {{.holds = library.state_size > 0U && (library.share_size > 0U || std::ranges::all_of(program.surfaces.nodes, [](const Node& node) static { return node.varying.empty(); })),
             .reason = "the shader libraries lack the buffer layout of a required bake kernel"},
            {.holds = domain.width > 0U && domain.height > 0U && std::max(domain.width, domain.height) <= (pictured ? most : std::uint32_t{1U << std::numeric_limits<float>::digits}),
                .reason = "the domain is empty or longer than this device can address"},
            {.holds = std::isfinite(domain.placement.texel) && (domain.placement.texel > 0.0F || (domain.positions != nullptr && !relief && domain.placement.texel >= 0.0F)),
                .reason = "the domain states no finite meters per texel"},
            {.holds = std::ranges::all_of(coordinates, [](float value) static { return std::isfinite(value); }) && domain.overlap >= 0.0F && domain.feather >= 0.0F && passes.finest >= 0.0F,
                .reason = "the placement and relief scales must be finite, with nonnegative distances"},
            {.holds =
                    !(domain.overlap > 0.0F) || domain.positions != nullptr
                    || ((domain.across != metal_wrap_mode_code_periodic || domain.width >= least_closed_side) && (domain.down != metal_wrap_mode_code_periodic || domain.height >= least_closed_side)),
                .reason = "a tile closed by a cut needs 10 texels or more along each side that repeats"},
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
            {.holds =
                    readable(samples, MTLDataTypeFloat) && readable(surfaces, MTLDataTypeFloat) && readable(labels, MTLDataTypeUInt) && (mesh == nil || mesh.pixelFormat == MTLPixelFormatRGBA32Float),
                .reason = "the input maps must be readable on this device at the domain size, with unsigned chart and region labels and RGBA32Float mesh surroundings"}});
}

auto validate_window(const material_raster& raster, const material_window& window) -> std::expected<void, Failure> {
    const auto& program = *raster.program;
    const auto& library = *program.library;
    const auto& domain = raster.bounds;
    const auto planes = viewed(window.planes, window.plane_count);
    const Output output{window};
    const auto target = output.size();
    const auto reduction = output.reduction;
    const bool inside = window.first.x < domain.width && window.first.y < domain.height && std::max(1UZ, target.width) <= (domain.width - window.first.x) / reduction
                        && std::max(1UZ, target.height) <= (domain.height - window.first.y) / reduction;
    std::vector<id<MTLTexture> _Nullable> outputs{output.rows};
    outputs.append_range(planes | std::views::transform(&material_plane::texture) | std::views::transform(borrowed));
    const auto writable = [&](const material_plane& plane) {
        const auto texture = borrowed(plane.texture);
        return texture.width == target.width && texture.height == target.height && library.accepts(texture, MTLTextureUsageShaderWrite, pixel_type(texture.pixelFormat)) && std::isfinite(plane.least)
               && std::isfinite(plane.most);
    };
    return graphics::scheduling::valid(
        {{.holds = inside && (output.rows != nil || !planes.empty()), .reason = "the output window and its source blocks must fit inside the domain"},
            {.holds = planes.size() == window.plane_count && std::ranges::all_of(planes, [&](const material_plane& plane) { return library.lanes(plane.property) > 0U; }),
                .reason = "a plane or its property is missing"},
            {.holds = std::ranges::all_of(planes, writable), .reason = "every plane needs a writable texture on this device at the common output size and a finite range"},
            {.holds = library.rows(output.rows, window.row_mask, MTLTextureUsageShaderWrite), .reason = "the row mask requires matching writable floating point array slices"},
            {.holds = independent(outputs, raster.supplied, program.images), .reason = "the bake destinations overlap one another or a material input"}});
}

}

// --- [BAKING]

auto material_raster::begin(const material_window& window) -> std::expected<void, Failure> {
    auto stated = request_of(window);
    return stated == request && !steps.empty() ? std::expected<void, Failure>{} : validate_window(*this, window).and_then([&] { return start(window, std::move(stated)); });
}

auto graphics::materials::baked(const material_program& program, const material_bake& bake, float footprint) -> std::expected<void, Failure> {
    return validate_domain(program, bake.domain, bake.environment, footprint).and_then([&] {
        material_raster raster{program.state, bake.domain, bake.environment, 1.0F, bake.pace, footprint};
        return raster.write(window_of(bake));
    });
}

auto graphics::materials::encoded(const material_program& program, const material_bake& bake, id<MTLCommandBuffer> commands) -> std::expected<void, Failure> {
    const auto& library = *program.state->library;
    auto& pipelines = library.machine->pipelines();
    std::vector<Pass> passes{};
    const auto gathered = [&] {
        material_raster raster{program.state, bake.domain, bake.environment, 1.0F, bake.pace};
        raster.send = [&](const Pass& pass) -> std::expected<void, Failure> {
            passes.push_back(pass);
            return {};
        };
        return raster.begin(window_of(bake)).and_then([&] { return raster.run_all(); });
    };
    const auto dispatch = [&](id<MTLComputeCommandEncoder> encoder) {
        const id backing = program.state->backing;
        NSMutableSet<id<MTLAllocation>>* const retained = commands.retainedReferences ? nil : [NSMutableSet new];
        const auto consumers = filled(backing != nil || retained != nil ? commands : nil);
        std::ranges::for_each(consumers, [&](id<MTLCommandBuffer> consumer) {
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
    return commands.device != library.device()                ? failure(Cause::invalid, "the command buffer and program use different devices")
           : commands.status > MTLCommandBufferStatusEnqueued ? failure(Cause::invalid, "the bake requires a command buffer still open for encoding")
                                                              : validate_domain(program, bake.domain, bake.environment, 0.0F).and_then(gathered).and_then(sent);
}

auto graphics::materials::rasterized(const material_program& program, const material_domain& domain, scheduling_pace pace, std::uint32_t wanted) -> std::expected<Baked_maps, Failure> {
    const auto device = program.state->library->device();
    const auto array = [&](std::uint32_t mask) {
        return graphics::scheduling::Shape{.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(domain.width, domain.height, 1U), .slices = static_cast<std::size_t>(std::popcount(mask))};
    };
    const auto surveyed = [&](id<MTLBuffer> found) -> std::expected<Baked_maps, Failure> {
        material_raster raster{program.state, domain, {}, 0.5F, pace};
        const Window all{.size = raster.extent};
        const auto count = raster.nodes().size();
        const auto every = static_cast<double>(std::popcount(wanted)) * sizeof(simd_float4) * all.texels();
        const bool once = 2.0 * every + raster.plan.peak <= static_cast<double>(graphics::materials::available(device));
        const id<MTLTexture> formed = once && wanted != 0U ? raster.storing.image(array(wanted)) : nil;
        const auto written = [&](const Tile& tile, id<MTLBuffer> state, id<MTLTexture> into, std::uint32_t mask) { raster.write_rows(tile, state, into, mask, true, tile.first, 1U); };
        const auto compared = [&](const Window& part) {
            std::ranges::for_each(tiles_in(part, raster.extent, raster.side), [&](const Tile& tile) {
                auto settings = raster.region(tile);
                settings.rows = wanted;
                const id<MTLBuffer> state = raster.bake_tile(tile, count);
                raster.enqueue(material_raster::pass({.name = "material_rows_compared"}, tile, {}, {{0U, found}, {3U, state}}, settings));
                std::ranges::for_each(filled(formed), [&](id<MTLTexture> into) { written(tile, state, into, wanted); });
            });
        };
        const auto kept = [&] -> std::expected<Baked_maps, Failure> {
            const auto& survey = *static_cast<const material_survey*>(found.contents);
            const auto rows = survey.varying;
            const auto texel = domain.placement.texel;
            const packed_float2 extent{texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)};
            const auto described = [&](id<MTLTexture> _Nullable image) {
                return Baked_maps{.maps = {.uniform_texel = survey.texel, .rows = (__bridge void*)image, .row_mask = rows, .extent = extent}, .rows = image};
            };
            const auto packed = [&](id<MTLTexture> image) {
                Schedule schedule{*program.state->library->machine, program.state->library->queue, pace, program.state->backing};
                auto varying = std::views::indices(std::uint32_t{material_texel_rows}) | std::views::filter([=](std::uint32_t row) { return (rows >> row & 1U) != 0U; });
                return schedule.finish([&] {
                    return each(varying, [&](std::uint32_t row) {
                        const auto from = material_row_slice(wanted, row);
                        const auto into = material_row_slice(rows, row);
                        const auto copy = [=](id<MTL4ComputeCommandEncoder> encoder) {
                            [encoder copyFromTexture:formed sourceSlice:from sourceLevel:0U toTexture:image destinationSlice:into destinationLevel:0U sliceCount:1U levelCount:1U];
                        };
                        return schedule.run(
                            Command{.touched = {{.resource = formed}, {.resource = image, .written = true}}, .encode = copy, .bytes = domain.width * std::size_t{domain.height} * sizeof(simd_float4)});
                    });
                });
            };
            const auto formed_again = [&](id<MTLTexture> image) {
                raster.queue(all, [&](const Window& part) {
                    std::ranges::for_each(tiles_in(part, raster.extent, raster.side), [&](const Tile& tile) { written(tile, raster.bake_tile(tile, count), image, rows); });
                });
                return raster.scheduled([&] { return raster.run_all(); });
            };
            return rows == 0U                        ? std::expected<Baked_maps, Failure>{described(nil)}
                   : rows == wanted && formed != nil ? std::expected<Baked_maps, Failure>{described(formed)}
                                                     : graphics::scheduling::texture(device, array(rows)).and_then([&](id<MTLTexture> image) {
                                                           return (formed != nil ? packed(image) : formed_again(image)).transform([&] { return described(image); });
                                                       });
        };
        raster.queue(all, compared);
        return raster.scheduled([&] { return raster.run_all(); }).and_then(kept);
    };
    return validate_domain(program, domain, {}, 0.0F).and_then([&] { return graphics::scheduling::buffer(device, bytes(material_survey{})); }).and_then(surveyed);
}
