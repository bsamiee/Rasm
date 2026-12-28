#include "scene.h"

#include <Foundation/Foundation.h>
#include <Metal/Metal.h>
#include <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <limits>
#include <memory>
#include <mutex>
#include <numbers>
#include <numeric>
#include <optional>
#include <ranges>
#include <set>
#include <span>
#include <string>
#include <string_view>
#include <type_traits>
#include <utility>
#include <vector>

#include "bake.hpp"
#include "baking/domain.hpp"
#include "baking/steps.hpp"
#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "graphics/reconstruction/frames.h"
#include "graphics/reconstruction/history.h"
#include "graphics/scheduling/plan.hpp"
#include "graphics/scheduling/queue.hpp"
#include "graphics/scheduling/transients.hpp"
#include "graphics/shading/color/spaces.h"
#include "library.hpp"
#include "sampler.hpp"
#include "scene.hpp"

#pragma clang assume_nonnull begin

using data::outcomes::each;
using data::outcomes::traverse;
using graphics::materials::answered;
using graphics::materials::borrowed;
using graphics::materials::Environment;
using graphics::materials::independent;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::Program;
using graphics::materials::Progress;
using graphics::materials::Sampled_surface;
using graphics::scheduling::Access;
using graphics::scheduling::Argument;
using graphics::scheduling::Bound;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
using graphics::scheduling::contain;
using graphics::scheduling::Digest;
using graphics::scheduling::failure;
using graphics::scheduling::Failure;
using graphics::scheduling::filled;
using graphics::scheduling::Framework;
using graphics::scheduling::Kernel;
using graphics::scheduling::Operation;
using graphics::scheduling::Pass;
using graphics::scheduling::planner_of;
using graphics::scheduling::Range;
using graphics::scheduling::required;
using graphics::scheduling::Rule;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::spelled;
using graphics::scheduling::stopped;
using graphics::scheduling::Storing;
using graphics::scheduling::Stream;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::valid;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto wanted_rows =
    (material_stored_rows(material_property_pores) - 1U)
    | material_stored_rows(
        material_property_glint_density, material_property_coarse_glint_density, material_property_slope_covariance, material_property_sky, material_property_wall, material_property_wall_depth);
constexpr auto coat_row = material_row(material_property_coat_height);
constexpr auto usual_texels = 1024U;
constexpr auto most_usual_cells = 1024U;
constexpr auto smooth_cells = 384U;
constexpr auto edge_vertices = 3U;
constexpr auto usual_rounding = 0.1F;
constexpr auto whole_share = 0.5F;
constexpr auto held_share = 0.25F;
constexpr auto most_refits = 8U;
constexpr auto strand_controls = 4UZ;
constexpr auto triangle_corners = 3UZ;
constexpr auto filtered_levels = 5UZ;
constexpr auto usual_side = 512U;
constexpr auto usual_filtered_side = 128U;
constexpr auto ring_breadth = std::numbers::pi_v<float> / 180.0F / 16.0F;
constexpr auto sun_radius = 0.00465F;
constexpr auto widest_sun = std::numbers::pi_v<float> / 200.0F;
constexpr auto sun_apart = std::numbers::pi_v<float> / 30.0F;
constexpr auto sun_contrast = 20.0F;
constexpr auto sun_margin = 3.0F;
constexpr auto least_cut = 8UZ;
constexpr auto plane_count = offsetof(material_picture, follows) / sizeof(void*);
constexpr auto first_guide = offsetof(material_picture, normals) / sizeof(void*);
constexpr auto depth_plane = offsetof(material_picture, depths) / sizeof(void*);
constexpr auto seen_planes = 3UZ;
constexpr auto traced_side = 8UZ;
constexpr auto rays_at_surface = 3U;
constexpr auto most_samples = 65536U;
constexpr auto usual_settled = 256U;
constexpr auto depth_span = 100.0F;
constexpr auto least_radius = 1.0e-6F;
constexpr auto least_distance = 1.01F;
constexpr material_bounds nowhere{
    .least = {std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity(), std::numeric_limits<float>::infinity()},
    .most = {-std::numeric_limits<float>::infinity(), -std::numeric_limits<float>::infinity(), -std::numeric_limits<float>::infinity()}
};

// --- [TYPES] ---------------------------------------------------------------------------

struct Panorama_sun {
    simd_float3 toward;
    float radius;
    simd_float3 irradiance;
    simd_float3 clear;
    material_sky_patch patch;
};

struct Panorama {
    id<MTLTexture> _Nullable image{};
    std::optional<Panorama_sun> sun{};
};

struct Surrounding_maps {
    std::uint64_t key;
    id<MTLTexture> _Nullable panorama;
    std::optional<Panorama_sun> sun;
    id<MTLTexture> radiance;
    id<MTLTexture> filtered;
};

struct Leveled_texture {
    id<MTLTexture> given;
    id<MTLTexture> ready;
};

struct Lighting {
    std::uint64_t key;
    material_light_rig rig;
    std::vector<metal_light> lights;
    std::vector<light_mask> masks;
    std::vector<lamp_emitter> emitters;
    std::vector<lamp_source> sources;
    std::vector<Leveled_texture> textures;
    std::vector<id<MTLAllocation>> reached;
    Surrounding_maps maps;
    metal_environment environment;
};

struct Surface_key {
    std::uint64_t whole{};
    std::uint64_t domain{};
    std::uint64_t around{};
};

struct Surface_rows {
    Surface_key key{};
    std::shared_ptr<const Program> program{};
    std::vector<id<MTLTexture>> inputs{};
    material_texel texel;
    std::uint64_t row_mask;
    id<MTLTexture> _Nullable rows;
    packed_float2 extent;
    std::optional<Sampled_surface> source{};

    auto forms() const -> bool { return source && rows != nil; }

    auto varies(material_property property) const -> bool { return (row_mask >> material_row(property) & 1U) != 0U; }

    auto scatters() const -> bool;
    auto is_pane(bool sheet) const -> bool;
    auto is_opaque(bool sheet) const -> bool;
};

struct Bake_place {
    std::uint32_t object;
    std::size_t ordinal;
    std::size_t slot;
    std::uint64_t domain;

    auto operator==(const Bake_place&) const -> bool = default;
};

struct Held_bake {
    Bake_place place;
    std::uint64_t around;
    std::shared_ptr<material_bake> bake;
};

struct Held_sampler {
    std::shared_ptr<const Surface_rows> surface;
    std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>> sampler;
};

struct Formed_picture {
    std::uint64_t contents{};
    std::uint32_t edit{};
    std::uint64_t held{};
    id<MTLTexture> _Nullable rows{};
    id<MTLTexture> _Nullable parts{};
};

struct Section {
    std::size_t surface{};
    std::uint64_t vertices{};
    std::uint64_t points{};
    std::uint64_t indices{};
    std::uint64_t objects{};
};

struct Form_key {
    std::uint64_t shape{};
    std::uint64_t topology{};
};

struct Form {
    Form_key key;
    std::vector<Section> sections{};
    std::vector<id<MTLAllocation>> reached{};
    id<MTLAccelerationStructure> structure{};
    material_bounds bounds{nowhere};
    std::uint32_t refits{};
};

struct Placed_shape {
    std::vector<std::shared_ptr<const Surface_rows>> surfaces;
    std::vector<std::uint32_t> materials;
    Form_key key{};
    material_relief relief;
    metal_fiber fiber;
    material_shape_instance instance;
};

struct Tables {
    id<MTLBuffer> record;
    std::vector<id<MTLAllocation>> reached;
};

struct Rays {
    std::vector<std::shared_ptr<const Form>> forms;
    std::vector<bool> panes;
    id<MTLAccelerationStructure> instances;
    Tables tables;
    std::vector<id<MTLAllocation>> reached;
};

struct Shapes {
    std::shared_ptr<const Library> library;
    std::vector<Placed_shape> placed;
    std::uint32_t edit;
    std::optional<Tables> plane;
    material_bounds bounds;
    std::shared_ptr<const Rays> rays;
    std::vector<std::shared_ptr<const Form>> earlier;

    auto scatters() const -> bool {
        return std::ranges::any_of(placed | std::views::transform(&Placed_shape::surfaces) | std::views::join, [](const auto& surface) static { return surface->scatters(); });
    }
};

struct Pending_form {
    Form form;
    MTL4PrimitiveAccelerationStructureDescriptor* descriptor;
    std::vector<Pass> passes{};
    std::vector<id<MTLAllocation>> supplied{};
    std::shared_ptr<const Form> source{};
    id<MTLBuffer> _Nullable outline{};
};

struct Affine {
    simd_float3x3 axes;
    simd_float3 origin;
};

}

struct material_lighting {
    explicit material_lighting(std::shared_ptr<const graphics::materials::Library> owner)
        : library{std::move(owner)} {}

    auto standing() const -> std::shared_ptr<const Lighting> {
        const std::unique_lock held{turn};
        return lit;
    }

    auto edit(const material_light_rig& rig) -> std::expected<void, Failure>;

    std::shared_ptr<const graphics::materials::Library> library;

private:
    std::shared_ptr<const Lighting> lit{};
    std::mutex editing{};
    mutable std::mutex turn{};
};

struct material_scene {
    struct Denoiser {
        std::shared_ptr<reconstruction_scaler> scaler{};
        Stream frames{};
        std::array<id<MTLTexture>, history_role_picture + 1U> planes{};
        id<MTLTexture> moving{};
        MTLSize traced{};
        MTLSize shown{};
        bool filters{};
    };

    struct Drawn_shot {
        shading_camera_view view{};
        std::weak_ptr<const Lighting> lighting{};
        std::uint64_t light{};
        std::uint64_t guides{};
        std::uint32_t edit{};
        std::uint32_t samples{};
        std::uint32_t frames{};
        std::uint32_t rested{};
        MTLSize size{};
        std::optional<Denoiser> denoiser{};
        Formed_picture formed{};
    };

    struct Picture {
        __weak id<MTLTexture> _Nullable destination;
        std::mutex turn{};
        std::vector<Drawn_shot> shots{};
        id<MTLBuffer> _Nullable paths{};

        explicit Picture(id<MTLTexture> output)
            : destination{output} {}
    };

    material_scene(std::shared_ptr<const Library> owner, std::shared_ptr<const Shapes> stated)
        : library{std::move(owner)}, shapes{std::move(stated)} {}

    auto standing() const -> std::shared_ptr<const Shapes> {
        const std::unique_lock held{turn};
        return shapes;
    }

    auto drawn_into(id<MTLTexture> _Nullable texture) const -> std::shared_ptr<Picture> {
        const std::unique_lock held{turn};
        const auto known = std::ranges::find_if(pictures, [&](const auto& picture) { return picture->destination == texture; });
        return known != pictures.end() ? *known : nullptr;
    }

    auto picture(id<MTLTexture> output, id<MTLTexture> _Nullable follows) -> std::shared_ptr<Picture> {
        const auto known = drawn_into(follows != nil ? follows : output);
        const auto stream = known != nullptr ? known : std::make_shared<Picture>(output);
        const std::unique_lock held{turn};
        std::erase_if(pictures, [&](const auto& other) {
            const id<MTLTexture> destination = other->destination;
            return other == stream || destination == nil || destination == output;
        });
        stream->destination = output;
        return pictures.emplace_back(stream);
    }

    std::shared_ptr<const Library> library;
    std::shared_ptr<const Shapes> shapes;
    std::vector<std::shared_ptr<Picture>> pictures{};
    std::vector<Held_bake> bakes{};
    std::vector<Held_sampler> samplers{};
    material_lighting usual{library};
    std::mutex editing{};
    std::mutex forming{};
    mutable std::mutex turn{};
};

namespace {

struct Lamps {
    std::vector<std::byte> records;
    std::uint32_t count;
    id<MTLBuffer> masks;
};

struct Drawing {
    std::shared_ptr<const Shapes> shapes;
    std::shared_ptr<const Lighting> lighting;
    Lamps lamps;
    Progress progress;
    MTLSize size;
    std::array<id<MTLTexture> _Nullable, plane_count> planes;
    bool moved;
    id<MTLBuffer> _Nullable traced_openings;
    id<MTLBuffer> _Nullable shaded_openings;
    id<MTLBuffer> _Nullable paths;
    std::vector<id<MTLAllocation>> reached;
    std::vector<std::shared_ptr<const void>> kept{};
};

struct Moving_frame {
    material_path_view view;
    std::uint32_t samples;
    std::uint32_t settled;
    bool follows;
    std::optional<std::uint32_t> rested;
};

struct Drawn_part {
    material_scene::Drawn_shot shown;
    bool whole;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto stored(simd_float3 value) -> packed_float3 { return {.x = value.x, .y = value.y, .z = value.z}; }

auto loaded(packed_float3 value) -> simd_float3 { return {value.x, value.y, value.z}; }

auto whole(float length) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::rint(length), 1.0F)); }

auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

auto handle(id<MTLTexture> _Nullable image) -> std::uint64_t { return std::bit_cast<std::uint64_t>(image.gpuResourceID); }

template <typename... Fact>
    requires(... && std::is_trivially_copyable_v<Fact>)
auto digest_of(const Fact&... fact) -> Digest {
    Digest held{};
    (..., held.add(std::as_bytes(std::span{&fact, 1UZ})));
    return held;
}

auto placed_at(std::string place) {
    return [place = std::move(place)](Failure cause) {
        cause.message = std::format("{}: {}", place, cause.message);
        cause.place = place;
        return cause;
    };
}

auto by_form(material_form form, std::invocable auto relief, std::invocable auto mesh, std::invocable auto strands) {
    switch (form) {
    case material_form_plane:
    case material_form_sphere:
    case material_form_cube:
    case material_form_positions:
        return relief();
    case material_form_mesh:
        return mesh();
    case material_form_strands:
        return strands();
    }
    __builtin_verbose_trap("graphics::materials", "a shape names a form outside its enumeration");
}

auto positive(packed_float2 size) -> bool { return size.x > 0.0F && size.y > 0.0F && std::isfinite(size.x) && std::isfinite(size.y); }

auto unset(packed_float2 size) -> bool { return size.x == 0.0F && size.y == 0.0F; }

// --- [SURFACES]

auto extent_of(const material_shape& shape, const material_surface& surface) -> packed_float2 {
    const auto side = surface.program != nullptr ? surface.program->state->width() : 1.0F;
    return !unset(surface.extent) ? surface.extent : !unset(shape.size) ? shape.size : packed_float2{side, side};
}

auto repeats(const material_shape& shape, packed_float2 extent) -> bool {
    const auto covers = [&](float origin, float size, float length) { return origin >= 0.0F && origin + size <= length * (1.0F + 0x1p-10F); };
    const auto size = unset(shape.size) ? extent : shape.size;
    const auto charted = [&](const mesh_body& mesh) {
        const auto inside = [](packed_float2 at) static { return at.x >= 0.0F && at.x <= 1.0F && at.y >= 0.0F && at.y <= 1.0F; };
        return mesh.coordinates != nullptr && std::ranges::all_of(data::outcomes::borrowed(mesh.coordinates, triangle_corners * mesh.triangle_count), inside);
    };
    return shape.form == material_form_mesh ? shape.mesh != nullptr && !charted(*shape.mesh)
                                            : shape.form != material_form_strands && !(covers(shape.origin.x, size.x, extent.x) && covers(shape.origin.y, size.y, extent.y));
}

auto surrounded(const material_shape& shape, const material_environment& around, std::size_t slot) -> std::uint64_t {
    const auto& passes = around.passes;
    const auto stated = [&] {
        auto key = digest_of(passes.finest, around.supply_count).add(std::as_bytes(data::outcomes::borrowed(around.supplies, around.supply_count)));
        const auto added = [&](const auto* _Nullable pass) {
            key.add(static_cast<std::uint64_t>(pass != nullptr));
            std::ranges::for_each(data::outcomes::borrowed(pass), [&](const auto& held) { key.add(bytes(held)); });
        };
        added(passes.relaxation);
        added(passes.exposure);
        added(passes.weathering);
        added(passes.wash);
        added(passes.grouping);
        added(passes.outline);
        return key;
    };
    return (shape.contents != 0U ? digest_of(shape.contents, slot) : stated()).value();
}

auto particular(const material_instance& instance) -> std::uint64_t {
    auto key = digest_of(instance.object, instance.instance, instance.face, instance.texture_count, instance.given_count)
                   .add(std::as_bytes(data::outcomes::borrowed(instance.textures, instance.texture_count)));
    std::ranges::for_each(data::outcomes::borrowed(instance.given, instance.given_count), [&](const material_node& node) {
        key.add(spelled(node.stage))
            .add(spelled(node.place))
            .add(std::uint64_t{node.size})
            .add(data::outcomes::borrowed(static_cast<const std::byte*>(node.record), node.size))
            .add(std::uint64_t{node.control_count})
            .add(std::as_bytes(data::outcomes::borrowed(node.controls, node.control_count)));
    });
    return key.value();
}

auto surface_key(const material_shape& shape, const material_surface& surface, std::size_t slot, packed_float2 extent) -> Surface_key {
    const auto baked = [&] {
        const auto environment = data::outcomes::borrowed(surface.environment);
        const auto raises = [](const material_environment& stated) static {
            const Environment held{stated};
            return held.outline || held.normals() != nil || held.supplied(material_property_height) != nil;
        };
        const auto around = environment.transform([&](const material_environment& stated) { return surrounded(shape, stated, slot); }).value_or(0U);
        const auto domain = digest_of(extent, surface.corner, surface.texels, repeats(shape, extent), environment.transform(raises).value_or(false) ? around : 0U).value();
        const auto instance = data::outcomes::borrowed(surface.instance).transform(particular).value_or(0U);
        return Surface_key{.whole = digest_of(surface.program->state.get(), domain, around, instance).value(), .domain = domain, .around = around};
    };
    const auto given = [&] {
        const bool named = shape.contents != 0U;
        return Surface_key{.whole = digest_of(surface.texel, named ? nullptr : surface.rows, shape.contents, named ? slot : 0UZ, surface.row_mask, extent).value()};
    };
    return surface.program != nullptr ? baked() : given();
}

// --- [BAKES]

auto domain_of(const material_program& program, const material_shape& shape, const material_surface& surface, packed_float2 extent) -> material_domain {
    const auto texels = surface.texels != 0U ? surface.texels : usual_texels;
    const auto texel = std::max(extent.x, extent.y) / static_cast<float>(texels);
    auto domain = material_program_domain_read(&program, extent.x, whole(extent.x / texel), whole(extent.y / texel));
    domain.placement.origin = {.x = surface.corner.x, .y = surface.corner.y, .z = 0.0F};
    const auto alone = [&] {
        domain.across = domain.down = metal_wrap_mode_code_clamp;
        domain.overlap = domain.feather = domain.stretch = 0.0F;
        return domain;
    };
    return repeats(shape, extent) ? domain : alone();
}

auto finest_of(material_domain domain) -> material_domain {
    constexpr auto finest = 1.0e-4F;
    constexpr auto longest = 1U << std::numeric_limits<float>::digits;
    const auto most = std::bit_floor(longest / std::max(domain.width, domain.height));
    const auto finer = std::min(most, std::bit_ceil(static_cast<std::uint32_t>(std::clamp(domain.placement.texel / finest, 1.0F, static_cast<float>(most)))));
    domain.width *= finer;
    domain.height *= finer;
    domain.placement.texel /= static_cast<float>(finer);
    return domain;
}

auto opened(const material_surface& surface, const material_domain& domain, const std::optional<Bake_place>& place, std::uint64_t around, std::vector<Held_bake>& bakes)
    -> std::expected<std::shared_ptr<material_bake>, Failure> {
    const auto instance = data::outcomes::borrowed(surface.instance);
    const auto found = std::ranges::find_if(bakes, [&](const Held_bake& held) { return place == held.place; });
    const auto edited = [&] {
        std::ranges::rotate(bakes.begin(), found, std::ranges::next(found));
        auto& held = bakes.front();
        const auto surroundings = data::outcomes::borrowed(surface.environment).value_or(material_environment{});
        return held.bake->edit(*surface.program, instance, held.around != around ? std::optional<const material_environment&>{surroundings} : std::nullopt).transform([&] {
            held.around = around;
            return held.bake;
        });
    };
    const auto created = [&] {
        return material_bake::create(*surface.program, instance, domain, data::outcomes::borrowed(surface.environment), place ? held_share : whole_share, scheduling_pace_shared)
            .transform([&](auto made) {
                const std::shared_ptr<material_bake> bake{std::move(made)};
                std::ranges::for_each(place, [&](const Bake_place& at) { bakes.insert(bakes.begin(), Held_bake{.place = at, .around = around, .bake = bake}); });
                return bake;
            });
    };
    return found != bakes.end() ? edited() : created();
}

auto delivered(const graphics::scheduling::Memory& memory, material_bake& bake, const material_domain& domain, const Progress& progress) -> std::expected<Surface_rows, Failure> {
    const auto texel = domain.placement.texel;
    return bake.measure(wanted_rows, progress).and_then([&](const std::optional<material_measure>& measure) -> std::expected<Surface_rows, Failure> {
        const auto described = [&](id<MTLTexture> _Nullable image) {
            return Surface_rows{.texel = measure->least, .row_mask = measure->varying, .rows = image, .extent = {texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)}};
        };
        const auto slices = static_cast<std::size_t>(std::popcount(measure->varying));
        const Shape shape{.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(domain.width, domain.height, 1U), .slices = slices};
        const auto written = [&](id<MTLTexture> image) { return bake.write({.rows = (__bridge void*)image, .row_mask = measure->varying}, progress).transform([&] { return described(image); }); };
        return slices == 0U ? std::expected<Surface_rows, Failure>{described(nil)} : texture(memory, shape).and_then(written);
    });
}

auto keep_within(std::vector<Held_bake>& bakes, std::span<const material_shape> stated, const Library& library) -> void {
    std::erase_if(bakes, [&](const Held_bake& held) { return std::cmp_less_equal(std::ranges::count(stated, held.place.object, &material_shape::object), held.place.ordinal); });
    const auto room = static_cast<double>(held_share) * static_cast<double>(library.room());
    const auto size = [](const Held_bake& held) static { return static_cast<double>(held.bake->cost().bytes); };
    const auto fits = [&](std::size_t index) { return index == 0U || std::ranges::fold_left(bakes | std::views::take(index + 1U) | std::views::transform(size), 0.0, std::plus{}) <= room; };
    const auto kept = std::ranges::count_if(std::views::indices(bakes.size()), fits);
    bakes.erase(bakes.begin() + kept, bakes.end());
}

auto form_surface(const Library& library,
    const material_shape& shape,
    const material_surface& surface,
    packed_float2 extent,
    const Surface_key& key,
    const std::optional<Bake_place>& place,
    std::vector<Held_bake>& bakes,
    const Progress& progress) -> std::expected<std::shared_ptr<const Surface_rows>, Failure> {
    const auto kept = [&](Surface_rows rows) {
        rows.key = key;
        return std::make_shared<const Surface_rows>(std::move(rows));
    };
    const auto supplied = [&] -> std::expected<std::shared_ptr<const Surface_rows>, Failure> {
        const auto rows = borrowed(surface.rows);
        return library.rows(rows, surface.row_mask, MTLTextureUsageShaderRead)
                   ? std::expected<std::shared_ptr<const Surface_rows>, Failure>{kept({.texel = surface.texel, .row_mask = surface.row_mask, .rows = rows, .extent = extent})}
                   : failure(Cause::invalid, "the row mask and readable floating point array do not describe the same rows on this device");
    };
    const auto baked = [&] {
        const auto& program = *surface.program;
        const auto domain = domain_of(program, shape, surface, extent);
        const auto rendered = [&](const std::shared_ptr<material_bake>& bake) {
            return delivered(library.queue->memory(), *bake, domain, progress).transform([&](Surface_rows rows) {
                rows.program = program.state;
                rows.inputs = bake->inputs();
                rows.source = bake->environment.outline
                                  ? std::nullopt
                                  : std::optional{Sampled_surface{.program = bake->stages.program, .owner = bake->domain.owner, .domain = finest_of(domain), .environment = bake->environment}};
                std::ranges::for_each(data::outcomes::borrowed(surface.instance), [&](const material_instance& instance) {
                    rows.inputs.append_range(data::outcomes::borrowed(instance.textures, instance.texture_count) | std::views::filter([](const void* image) static {
                        return image != nullptr;
                    }) | std::views::transform(borrowed));
                });
                return kept(std::move(rows));
            });
        };
        return valid({{.holds = program.state->library.get() == &library, .reason = "the program belongs to another material library"},
                         {.holds = std::max(domain.width, domain.height) <= library.longest_side(), .reason = "the maps exceed this device's resolution"},
                         {.holds = std::isfinite(surface.corner.x) && std::isfinite(surface.corner.y), .reason = "the bake needs a finite corner"}})
            .and_then([&] { return opened(surface, domain, place, key.around, bakes); })
            .and_then(rendered);
    };
    return !positive(extent) ? failure(Cause::invalid, "maps state their finite positive extent in meters") : surface.program != nullptr ? baked() : supplied();
}

auto is_sheet(const material_relief& relief) -> bool { return relief.form == material_form_positions || (relief.form == material_form_plane && !(relief.thickness > 0.0F)); }

auto part_of(const Placed_shape& shape, const Section& section) -> material_part {
    const auto& surface = *shape.surfaces[section.surface];
    return {
        .uniform_texel = surface.texel,
        .rows = handle(surface.rows),
        .varying = surface.rows != nil ? surface.row_mask : 0U,
        .vertices = section.vertices,
        .points = section.points,
        .indices = section.indices,
        .objects = section.objects,
        .extent = surface.extent,
        .material = shape.materials[section.surface],
        .sheet = is_sheet(shape.relief) ? 1U : 0U,
        .fiber = shape.fiber
    };
}

// --- [PLACEMENT]

auto frame_of(const material_shape& shape) -> Affine {
    const auto turn = simd_float4{shape.turn.x, shape.turn.y, shape.turn.z, shape.turn.w};
    const auto rotation = simd_length_squared(turn) > 0.0F ? simd_matrix3x3(simd_normalize(simd_quaternion(turn))) : matrix_identity_float3x3;
    const auto standing = [&](const mesh_frame& frame) {
        return Affine{.axes = simd_mul(rotation, simd_matrix(loaded(frame.x), loaded(frame.y), loaded(frame.z))), .origin = simd_mul(rotation, loaded(frame.origin)) + loaded(shape.center)};
    };
    const auto* const body = shape.form == material_form_mesh && shape.mesh != nullptr ? shape.mesh->frame : nullptr;
    return data::outcomes::borrowed(body).transform(standing).value_or(Affine{.axes = rotation, .origin = loaded(shape.center)});
}

auto described(const Affine& frame) -> material_frame {
    return {.axes = {stored(frame.axes.columns[0]), stored(frame.axes.columns[1]), stored(frame.axes.columns[2])}, .origin = stored(frame.origin)};
}

auto joined(const material_bounds& first, const material_bounds& second) -> material_bounds {
    return {.least = stored(simd_min(loaded(first.least), loaded(second.least))), .most = stored(simd_max(loaded(first.most), loaded(second.most)))};
}

auto around(packed_float3 point, float radius) -> material_bounds {
    const auto at = loaded(point);
    return simd_all(simd_abs(at) < std::numeric_limits<float>::infinity()) ? material_bounds{.least = stored(at - radius), .most = stored(at + radius)} : nowhere;
}

auto placed_bounds(const material_bounds& held, const material_frame& frame) -> material_bounds {
    const auto axes = simd_matrix(loaded(frame.axes.c0), loaded(frame.axes.c1), loaded(frame.axes.c2));
    const auto low = loaded(held.least);
    const auto high = loaded(held.most);
    const auto corner = [&](std::uint32_t at) {
        const simd_float3 local{(at & 1U) != 0U ? high.x : low.x, (at & 2U) != 0U ? high.y : low.y, (at & 4U) != 0U ? high.z : low.z};
        return around(stored(simd_mul(axes, local) + loaded(frame.origin)), 0.0F);
    };
    return std::ranges::fold_left(std::views::indices(8U) | std::views::transform(corner), nowhere, joined);
}

// --- [FORM_KEYS]

auto relief_of(const material_shape& shape, const Surface_rows& surface) -> material_relief {
    const auto size = unset(shape.size) ? surface.extent : shape.size;
    const auto positions = shape.form == material_form_positions ? borrowed(shape.positions) : nil;
    const bool raised = surface.varies(material_property_coat_height);
    const auto detail = positions != nil ? std::max(positions.width, positions.height) : raised ? std::max(surface.rows.width, surface.rows.height) : 0UZ;
    const auto natural = detail > 0U ? std::min(static_cast<std::uint32_t>(detail), most_usual_cells) : shape.form == material_form_plane ? 1U : smooth_cells;
    const auto cells = shape.cells != 0U ? shape.cells : natural;
    const auto longest = std::max(size.x, size.y);
    const auto along = [&](float side) { return whole(static_cast<float>(cells) * (side / longest)) + edge_vertices; };
    const auto face = std::max(cells / 3U, 1U) + 1U;
    const bool cube = shape.form == material_form_cube;
    return {
        .form = shape.form,
        .columns = cube ? 3U * face + 2U : along(size.x),
        .rows = cube ? 2U * face + 2U : along(size.y),
        .height_slice = raised ? material_row_slice(surface.row_mask, coat_row) : std::numeric_limits<std::uint32_t>::max(),
        .extent = surface.extent,
        .origin = shape.origin,
        .size = size,
        .thickness = shape.thickness,
        .rounding = shape.rounding > 0.0F ? shape.rounding : usual_rounding,
        .height = surface.texel.coat_height
    };
}

auto form_key(const material_shape& shape, std::span<const std::shared_ptr<const Surface_rows>> surfaces, const material_relief& relief, const Affine& frame) -> Form_key {
    const bool named = shape.contents != 0U;
    const auto heights = [&] {
        const auto& surface = *surfaces.front();
        const auto topology = digest_of(relief.form, relief.columns, relief.rows, relief.thickness > 0.0F, surface.is_opaque(is_sheet(relief))).value();
        const auto raised = surface.varies(material_property_coat_height) ? surface.key.whole : 0U;
        return Form_key{.shape = digest_of(relief, named ? nullptr : shape.positions, shape.contents, topology, raised).value(), .topology = topology};
    };
    const auto triangles = [&] {
        const auto& mesh = *shape.mesh;
        const auto scale = simd_float3{simd_length(frame.axes.columns[0]), simd_length(frame.axes.columns[1]), simd_length(frame.axes.columns[2])};
        auto key = digest_of(shape.form, shape.contents, mesh.vertex_count, mesh.triangle_count, mesh.coordinates == nullptr ? stored(scale) : packed_float3{});
        const std::array<const void*, 6> places{mesh.positions, mesh.triangles, mesh.normals, mesh.coordinates, mesh.slots, mesh.parts};
        key.add(std::as_bytes(std::span{places}.first(named ? 0U : places.size())));
        std::ranges::for_each(surfaces, [&](const auto& surface) { key.add(digest_of(surface->extent, surface->is_opaque(false)).value()); });
        return Form_key{.shape = key.value()};
    };
    const auto fibers = [&] {
        return Form_key{.shape = digest_of(shape.form, shape.contents, shape.point_count, shape.segment_count, named ? nullptr : shape.points, named ? nullptr : shape.segments).value()};
    };
    return by_form(shape.form, heights, triangles, fibers);
}

// --- [FORMS]

auto triangles_of(std::uint64_t vertices, std::size_t vertex_bytes, std::size_t count, bool opaque) -> MTL4AccelerationStructureTriangleGeometryDescriptor* {
    MTL4AccelerationStructureTriangleGeometryDescriptor* const geometry = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
    geometry.vertexBuffer = MTL4BufferRange{vertices, vertex_bytes};
    geometry.vertexStride = sizeof(material_vertex);
    geometry.triangleCount = count;
    geometry.opaque = opaque;
    return geometry;
}

auto structured(NSArray<MTL4AccelerationStructureGeometryDescriptor*>* geometry, bool refits) -> MTL4PrimitiveAccelerationStructureDescriptor* {
    MTL4PrimitiveAccelerationStructureDescriptor* const described = [MTL4PrimitiveAccelerationStructureDescriptor new];
    described.geometryDescriptors = geometry;
    described.usage = refits ? MTLAccelerationStructureUsageRefit : MTLAccelerationStructureUsageNone;
    return described;
}

auto pend_relief(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    const auto& relief = placed.relief;
    const auto& surface = *placed.surfaces.front();
    const auto positions = shape.form == material_form_positions ? borrowed(shape.positions) : nil;
    const auto nodes = std::size_t{relief.columns} * relief.rows;
    const auto cells = (std::size_t{relief.columns} - 1U) * (relief.rows - 1U);
    const auto corners = std::saturating_mul(2U * triangle_corners, cells + 1U);
    Storing storing{.memory = library.queue->memory()};
    const id<MTLBuffer> vertices = storing.room<material_vertex>(nodes, MTLResourceStorageModeShared);
    const id<MTLBuffer> indices = storing.room<std::uint32_t>(corners);
    const auto meshed = [&] {
        auto* const geometry = triangles_of(vertices.gpuAddress, sizeof(material_vertex) * nodes, corners / triangle_corners, surface.is_opaque(is_sheet(placed.relief)));
        geometry.indexBuffer = MTL4BufferRange{indices.gpuAddress, sizeof(std::uint32_t) * corners};
        geometry.indexType = MTLIndexTypeUInt32;
        return Pending_form {
            .form = {.key = placed.key, .sections = {{.vertices = vertices.gpuAddress, .indices = indices.gpuAddress}}, .reached = {vertices, indices}}, .descriptor = structured(@[ geometry ], true),
            .passes = {Pass{
                .kernel = {.name = "material_relief_mesh"},
                .grid = MTLSizeMake(relief.columns, relief.rows, 1U),
                .textures = {surface.rows, positions},
                .arguments = {{.slot = 0U, .value = Range{.buffer = vertices}}, {.slot = 1U, .value = Range{.buffer = indices}}, {.slot = 2U, .value = bytes(relief)}}
            }},
            .outline = vertices
        };
    };
    return std::move(storing.outcome).transform(meshed);
}

auto pend_mesh(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    const auto& mesh = *shape.mesh;
    const auto corner_count = triangle_corners * mesh.triangle_count;
    const auto slots = data::outcomes::borrowed(mesh.slots, mesh.triangle_count);
    const auto parts = data::outcomes::borrowed(mesh.parts, mesh.triangle_count);
    const auto last = placed.surfaces.size() - 1U;
    const auto slot_of = [&](std::uint32_t triangle) { return slots.empty() ? 0UZ : std::min(std::size_t{slots[triangle]}, last); };
    std::vector<std::vector<std::uint32_t>> groups(placed.surfaces.size());
    std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(mesh.triangle_count)), [&](std::uint32_t triangle) { groups[slot_of(triangle)].push_back(triangle); });
    const auto order = groups | std::views::join | std::ranges::to<std::vector>();
    const auto named = parts.empty() ? std::vector<std::uint32_t>{} : order | std::views::transform([&](std::uint32_t triangle) { return parts[triangle]; }) | std::ranges::to<std::vector>();
    Storing storing{.memory = library.queue->memory()};
    const auto supply = [&](const auto* _Nullable first, std::size_t count) { return first != nullptr ? storing.copy(data::outcomes::borrowed(first, count)) : nil; };
    const id<MTLBuffer> positions = supply(mesh.positions, mesh.vertex_count);
    const id<MTLBuffer> triangles = supply(mesh.triangles, corner_count);
    const id<MTLBuffer> normals = supply(mesh.normals, corner_count);
    const id<MTLBuffer> coordinates = supply(mesh.coordinates, corner_count);
    const id<MTLBuffer> ordered = storing.copy(order);
    const id<MTLBuffer> objects = named.empty() ? nil : storing.copy(named);
    const id<MTLBuffer> vertices = storing.room<material_vertex>(corner_count, MTLResourceStorageModeShared);
    const auto axes = placed.instance.frame.axes;
    const packed_float3 scale{simd_length(loaded(axes.c0)), simd_length(loaded(axes.c1)), simd_length(loaded(axes.c2))};
    const auto arranged = [&] {
        Pending_form pending{.form = {.key = placed.key, .reached = {vertices}}, .descriptor = {}, .outline = vertices};
        pending.form.reached.append_range(filled(objects));
        pending.supplied =
            std::array{filled(positions), filled(triangles), filled(normals), filled(coordinates), filled(ordered)} | std::views::join | std::ranges::to<std::vector<id<MTLAllocation>>>();
        NSMutableArray<MTL4AccelerationStructureGeometryDescriptor*>* const geometry = [NSMutableArray arrayWithCapacity:groups.size()];
        auto first = 0UZ;
        std::ranges::for_each(std::views::enumerate(groups) | std::views::filter([](const auto& group) static { return !std::get<1>(group).empty(); }), [&](const auto& group) {
            const auto& [index, held] = group;
            const auto slot = static_cast<std::size_t>(index);
            const auto offset = triangle_corners * sizeof(material_vertex) * first;
            const auto length = triangle_corners * sizeof(material_vertex) * held.size();
            const material_triangles body{
                .positions = positions.gpuAddress,
                .corners = triangles.gpuAddress,
                .normals = normals != nil ? normals.gpuAddress : 0U,
                .coordinates = coordinates != nil ? coordinates.gpuAddress : 0U,
                .order = ordered.gpuAddress + sizeof(std::uint32_t) * first,
                .extent = placed.surfaces[slot]->extent,
                .scale = scale
            };
            pending.passes.push_back(Pass{
                .kernel = {.name = "material_body_mesh"},
                .grid = MTLSizeMake(held.size(), 1U, 1U),
                .arguments = {{.slot = 0U, .value = Range{.buffer = vertices, .offset = offset}}, {.slot = 1U, .value = bytes(body)}},
                .reached = pending.supplied
            });
            pending.form.sections.push_back({.surface = slot, .vertices = vertices.gpuAddress + offset, .objects = objects != nil ? objects.gpuAddress + sizeof(std::uint32_t) * first : 0U});
            [geometry addObject:triangles_of(vertices.gpuAddress + offset, length, held.size(), placed.surfaces[slot]->is_opaque(is_sheet(placed.relief)))];
            first += held.size();
        });
        pending.descriptor = structured(geometry, false);
        return pending;
    };
    return std::move(storing.outcome).transform(arranged);
}

auto pend_strands(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    Storing storing{.memory = library.queue->memory()};
    const auto controls = data::outcomes::borrowed(shape.points, shape.point_count);
    const auto starts = data::outcomes::borrowed(shape.segments, shape.segment_count);
    const id<MTLBuffer> points = storing.copy(controls);
    const id<MTLBuffer> segments = storing.copy(starts);
    const auto arranged = [&] {
        MTL4AccelerationStructureCurveGeometryDescriptor* const geometry = [MTL4AccelerationStructureCurveGeometryDescriptor new];
        geometry.controlPointBuffer = MTL4BufferRange{points.gpuAddress, controls.size_bytes()};
        geometry.controlPointCount = controls.size();
        geometry.controlPointStride = sizeof(material_strand_point);
        geometry.radiusBuffer = MTL4BufferRange{points.gpuAddress + offsetof(material_strand_point, radius), controls.size_bytes() - offsetof(material_strand_point, radius)};
        geometry.radiusStride = sizeof(material_strand_point);
        geometry.indexBuffer = MTL4BufferRange{segments.gpuAddress, starts.size_bytes()};
        geometry.indexType = MTLIndexTypeUInt32;
        geometry.segmentCount = starts.size();
        geometry.segmentControlPointCount = strand_controls;
        geometry.curveBasis = MTLCurveBasisCatmullRom;
        geometry.curveEndCaps = MTLCurveEndCapsSphere;
        geometry.opaque = YES;
        const auto reach = [](const material_strand_point& at) static { return around(at.position, at.radius); };
        return Pending_form {
            .form =
                {.key = placed.key,
                    .sections = {{.points = points.gpuAddress, .indices = segments.gpuAddress}},
                    .reached = {points, segments},
                    .bounds = std::ranges::fold_left(controls | std::views::transform(reach), nowhere, joined)},
            .descriptor = structured(@[ geometry ], false)
        };
    };
    return std::move(storing.outcome).transform(arranged);
}

auto pend(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    return by_form(shape.form, [&] { return pend_relief(library, shape, placed); }, [&] { return pend_mesh(library, shape, placed); }, [&] { return pend_strands(library, shape, placed); });
}

// --- [STRUCTURES]

auto structure_built(id<MTLAccelerationStructure> structure,
    MTL4AccelerationStructureDescriptor* descriptor,
    id<MTLBuffer> scratch,
    std::vector<id<MTLAllocation>> read,
    std::optional<id<MTLAccelerationStructure>> source = std::nullopt) -> Command {
    const auto range = MTL4BufferRange{scratch.gpuAddress, scratch.length};
    read.append_range(source);
    std::vector<Access> touched{{.resource = structure, .written = true}, {.resource = scratch, .written = true}};
    touched.append_range(read | std::views::transform([](id<MTLAllocation> resource) static { return Access{.resource = resource}; }));
    return {.touched = std::move(touched), .encode = [=](id<MTL4ComputeCommandEncoder> encoder) {
                source ? [encoder refitAccelerationStructure:*source descriptor:descriptor destination:structure scratchBuffer:range]
                       : [encoder buildAccelerationStructure:structure descriptor:descriptor scratchBuffer:range];
            }};
}

auto structure_of(const Library& library, MTL4AccelerationStructureDescriptor* descriptor) -> std::expected<id<MTLAccelerationStructure>, Failure> {
    const auto device = library.device();
    const auto length = [device accelerationStructureSizesWithDescriptor:descriptor].accelerationStructureSize;
    const bool fits = length > 0U && length <= library.room();
    return required(fits ? [device newAccelerationStructureWithSize:length] : nil, nil, "the shapes do not fit on this device", Cause::out_of_memory);
}

auto build_forms(const Library& library, std::vector<Pending_form>& pending) -> std::expected<void, Failure> {
    const auto device = library.device();
    const auto scratch_of = [&](const Pending_form& held) {
        const auto sizes = [device accelerationStructureSizesWithDescriptor:held.descriptor];
        return static_cast<std::size_t>(held.source ? sizes.refitScratchBufferSize : sizes.buildScratchBufferSize);
    };
    const auto length = std::ranges::fold_left(pending | std::views::transform(scratch_of), 0UZ, std::ranges::max);
    const auto opened = [&](Pending_form& held) {
        return structure_of(library, held.descriptor).transform([&](id<MTLAccelerationStructure> structure) {
            held.form.structure = structure;
            held.form.refits = held.source ? held.source->refits + 1U : 0U;
        });
    };
    const auto built = [&](id<MTLBuffer> scratch) {
        return library.queue->submit([&](Schedule& schedule) {
            return each(pending | std::views::transform(&Pending_form::passes) | std::views::join, [&](const Pass& pass) { return schedule.run(pass); }).and_then([&] {
                return each(pending, [&](const Pending_form& held) {
                    return schedule.run(structure_built(held.form.structure, held.descriptor, scratch, held.form.reached, held.source ? std::optional{held.source->structure} : std::nullopt));
                });
            });
        });
    };
    const auto outlined = [&](Pending_form& held) {
        std::ranges::for_each(filled(held.outline), [&](id<MTLBuffer> outline) {
            const auto vertices = data::outcomes::borrowed(static_cast<const material_vertex*>(outline.contents), outline.length / sizeof(material_vertex));
            held.form.bounds = std::ranges::fold_left(vertices | std::views::transform([](const material_vertex& at) static { return around(at.position, 0.0F); }), nowhere, joined);
        });
    };
    return each(pending, opened).and_then([&] { return buffer(library.queue->memory(), length); }).and_then(built).transform([&] { std::ranges::for_each(pending, outlined); });
}

auto make_tables(const Library& library, std::span<const Placed_shape> placed, std::span<const std::shared_ptr<const Form>> forms) -> std::expected<Tables, Failure> {
    static constexpr std::array<Section, 1> flat{};
    std::vector<material_shape_instance> instances{};
    std::vector<material_part> parts{};
    std::vector<id<MTLAllocation>> reached{};
    std::ranges::for_each(std::views::enumerate(placed), [&](const auto& entry) {
        const auto& [index, shape] = entry;
        auto instance = shape.instance;
        instance.first = static_cast<std::uint32_t>(parts.size());
        instances.push_back(instance);
        const auto sections = forms.empty() ? std::span<const Section>{flat} : std::span<const Section>{forms[static_cast<std::size_t>(index)]->sections};
        parts.append_range(sections | std::views::transform([&](const Section& section) { return part_of(shape, section); }));
        reached.append_range(shape.surfaces | std::views::transform([](const auto& surface) static { return filled(surface->rows); }) | std::views::join);
    });
    Storing storing{.memory = library.queue->memory()};
    const id<MTLBuffer> placement = storing.copy(instances);
    const id<MTLBuffer> table = storing.copy(parts);
    return std::move(storing.outcome)
        .and_then([&] { return buffer(library.queue->memory(), bytes(material_tables{.instances = placement.gpuAddress, .parts = table.gpuAddress})); })
        .transform([&](id<MTLBuffer> record) {
            reached.append_range(std::array<id<MTLAllocation>, 3>{placement, table, record});
            return Tables{.record = record, .reached = std::move(reached)};
        });
}

auto make_rays(const Library& library, std::span<const material_shape> stated, std::span<const Placed_shape> placed, std::span<const std::shared_ptr<const Form>> earlier)
    -> std::expected<std::shared_ptr<const Rays>, Failure> {
    const auto device = library.device();
    std::vector<std::shared_ptr<const Form>> known = earlier | std::ranges::to<std::vector>();
    std::vector<Pending_form> pending{};
    std::vector<std::size_t> chosen{};
    const auto found_at = [&](const Form_key& key) {
        const auto held = std::ranges::find(known, key.shape, [](const auto& form) static { return form->key.shape; });
        const auto coming = std::ranges::find(pending, key.shape, [](const Pending_form& form) static { return form.form.key.shape; });
        return static_cast<std::size_t>(held != known.end() ? held - known.begin() : static_cast<std::ptrdiff_t>(known.size()) + (coming - pending.begin()));
    };
    const auto planned = [&](const auto& entry) -> std::expected<void, Failure> {
        const auto& [index, shape] = entry;
        const auto at = found_at(shape.key);
        chosen.push_back(at);
        const auto formed = [&] {
            return pend(library, stated[static_cast<std::size_t>(index)], shape).transform_error(placed_at(std::format("shapes[{}]", index))).transform([&](Pending_form made) {
                const auto same = std::ranges::find_if(known, [&](const auto& form) { return shape.key.topology != 0U && form->key.topology == shape.key.topology && form->refits < most_refits; });
                made.source = same != known.end() ? *same : nullptr;
                pending.push_back(std::move(made));
            });
        };
        return at < known.size() + pending.size() ? std::expected<void, Failure>{} : formed();
    };
    const auto instanced = [&] -> std::expected<std::shared_ptr<const Rays>, Failure> {
        known.append_range(pending | std::views::transform([](Pending_form& made) static { return std::make_shared<const Form>(std::move(made.form)); }));
        Rays rays{.forms = chosen | std::views::transform([&](std::size_t at) { return known[at]; }) | std::ranges::to<std::vector>(), .panes = {}, .instances = {}, .tables = {}, .reached = {}};
        std::vector<MTLIndirectAccelerationStructureInstanceDescriptor> descriptors{};
        std::ranges::for_each(std::views::zip(placed, rays.forms), [&](const auto& pair) {
            const auto& [shape, form] = pair;
            descriptors.push_back(
                {.transformationMatrix = std::bit_cast<MTLPackedFloat4x3>(shape.instance.frame),
                    .options = MTLAccelerationStructureInstanceOptionNone,
                    .mask = std::numeric_limits<std::uint8_t>::max(),
                    .intersectionFunctionTableOffset = static_cast<std::uint32_t>(material_ray_kinds * rays.panes.size()),
                    .userID = 0U,
                    .accelerationStructureID = form->structure.gpuResourceID});
            rays.panes.append_range(form->sections | std::views::transform([&](const Section& section) { return shape.surfaces[section.surface]->is_pane(is_sheet(shape.relief)); }));
            rays.reached.append_range(form->reached);
            rays.reached.push_back(form->structure);
        });
        const auto standing = [&](id<MTLBuffer> table) {
            MTL4InstanceAccelerationStructureDescriptor* const descriptor = [MTL4InstanceAccelerationStructureDescriptor new];
            descriptor.instanceDescriptorBuffer = MTL4BufferRange{table.gpuAddress, table.length};
            descriptor.instanceCount = descriptors.size();
            descriptor.instanceDescriptorStride = sizeof(MTLIndirectAccelerationStructureInstanceDescriptor);
            descriptor.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeIndirect;
            const auto length = [device accelerationStructureSizesWithDescriptor:descriptor].buildScratchBufferSize;
            return structure_of(library, descriptor).and_then([&](id<MTLAccelerationStructure> structure) {
                return buffer(library.queue->memory(), length).and_then([&](id<MTLBuffer> scratch) {
                    auto read = rays.reached;
                    read.push_back(table);
                    return library.queue->submit([&](Schedule& schedule) { return schedule.run(structure_built(structure, descriptor, scratch, std::move(read))); }).transform([&] {
                        rays.instances = structure;
                        rays.reached.push_back(structure);
                    });
                });
            });
        };
        return buffer(library.queue->memory(), std::as_bytes(std::span{descriptors}))
            .and_then(standing)
            .and_then([&] { return make_tables(library, placed, rays.forms); })
            .transform([&](Tables tables) {
                rays.reached.append_range(tables.reached);
                rays.tables = std::move(tables);
                return std::make_shared<const Rays>(std::move(rays));
            });
    };
    return each(std::views::enumerate(placed), planned).and_then([&] { return pending.empty() ? std::expected<void, Failure>{} : build_forms(library, pending); }).and_then(instanced);
}

// --- [REQUIREMENTS]

auto accepted(const Library& library, const material_shape& shape, const std::string& place) -> std::expected<void, Failure> {
    const auto ruled = [&](bool holds, std::string_view reason) { return Rule{.holds = holds, .reason = reason, .control = place}; };
    const auto relieved = [&] {
        const auto side = std::size_t{std::saturating_add(shape.cells, edge_vertices)};
        const bool shown = shape.form != material_form_positions || library.accepts(borrowed(shape.positions), MTLTextureUsageShaderRead);
        return valid(
            {ruled(unset(shape.size) || positive(shape.size), "needs a finite positive size, or none"),
                ruled(std::isfinite(shape.origin.x) && std::isfinite(shape.origin.y), "needs a finite origin"),
                ruled(shape.thickness >= 0.0F && std::isfinite(shape.thickness), "needs a finite thickness of 0 or more"),
                ruled(std::saturating_mul(6UZ, std::saturating_mul(side, side)) <= UINT32_MAX, "takes more cells than 32-bit corners can name"),
                ruled(shape.form != material_form_cube || (shape.rounding >= 0.0F && shape.rounding <= 1.0F), "is a cube, whose rounding lies from 0 to 1"),
                ruled(shown, "takes its form from positions and needs a readable texture of them on this device")});
    };
    const auto triangulated = [&] {
        const auto mesh = shape.mesh != nullptr ? *shape.mesh : mesh_body{};
        const auto corners = data::outcomes::borrowed(mesh.triangles, std::saturating_mul(triangle_corners, mesh.triangle_count));
        const bool stated = mesh.positions != nullptr && !corners.empty() && std::in_range<std::uint32_t>(corners.size());
        return valid({ruled(stated, "is a mesh and needs positions and 1 to 1,431,655,765 triangles")}).and_then([&] {
            return valid({ruled(std::ranges::all_of(corners, [&](std::uint32_t corner) { return corner < mesh.vertex_count; }), "has a triangle past its positions")});
        });
    };
    const auto grown = [&] {
        const auto starts = data::outcomes::borrowed(shape.segments, shape.segment_count);
        const bool pointed = shape.points != nullptr && shape.point_count >= strand_controls && std::in_range<std::uint32_t>(shape.point_count);
        return valid({ruled(pointed && !starts.empty() && std::in_range<std::uint32_t>(starts.size()), "is made of strands and needs four or more points and a segment")}).and_then([&] {
            return valid({ruled(std::ranges::all_of(starts, [&](std::uint32_t first) { return first <= shape.point_count - strand_controls; }), "has a segment that reaches past its points")});
        });
    };
    const auto frame = frame_of(shape);
    const auto volume = simd_determinant(frame.axes);
    const bool stands = std::abs(volume) > 0.0F && std::isfinite(volume) && std::isfinite(simd_length_squared(frame.origin));
    return valid({ruled(shape.form <= material_form_strands, "names no form"),
                     ruled(!data::outcomes::borrowed(shape.surfaces, shape.surface_count).empty(), "needs a surface"),
                     ruled(stands, "stands at no finite place")})
        .and_then([&] { return by_form(shape.form, relieved, triangulated, grown); });
}

auto flat_bounds(const Placed_shape& placed) -> material_bounds {
    const auto& relief = placed.relief;
    const simd_float3 half{0.5F * relief.size.x, 0.5F * relief.size.y, 0.0F};
    return placed_bounds({.least = stored(-half - simd_float3{0.0F, 0.0F, relief.thickness}), .most = stored(half)}, placed.instance.frame);
}

auto spread_bounds(std::span<const Placed_shape> placed, const Rays& rays) -> material_bounds {
    return std::ranges::fold_left(
        std::views::zip_transform([](const Placed_shape& shape, const auto& form) static { return placed_bounds(form->bounds, shape.instance.frame); }, placed, rays.forms), nowhere, joined);
}

auto numbered(std::span<const material_shape> stated) -> std::vector<std::size_t> {
    return std::views::indices(stated.size())
           | std::views::transform([=](std::size_t at) { return static_cast<std::size_t>(std::ranges::count(stated.first(at), stated[at].object, &material_shape::object)); })
           | std::ranges::to<std::vector>();
}

// --- [SURFACES]

auto Surface_rows::scatters() const -> bool {
    const auto& surface = texel.surface;
    return surface.subsurface.w > 0.0F || simd_reduce_max(surface.scattering.xyz) > 0.0F || varies(material_property_subsurface) || varies(material_property_scattering);
}

auto Surface_rows::is_pane(bool sheet) const -> bool {
    const auto& surface = texel.surface;
    const bool walled = surface.thin_wall >= 1.0F || varies(material_property_geometry_thin_walled) || (sheet && (surface.thickness > 0.0F || varies(material_property_thickness)));
    return walled && (surface.transmission.w >= 1.0F || varies(material_property_transmission));
}

auto Surface_rows::is_opaque(bool sheet) const -> bool { return texel.surface.opacity >= 1.0F && !varies(material_property_geometry_opacity) && !is_pane(sheet); }

// --- [SHAPES]

auto traces_rays(id<MTLDevice> device) -> bool { return device.supportsRaytracing && [device supportsFamily:MTLGPUFamilyApple9]; }

auto with_rays(Shapes shapes, std::span<const material_shape> stated) -> std::expected<std::shared_ptr<const Shapes>, Failure> {
    const auto library = shapes.library;
    const auto traced = [&](std::shared_ptr<const Rays> rays) {
        shapes.bounds = spread_bounds(shapes.placed, *rays);
        shapes.rays = std::move(rays);
        shapes.earlier.clear();
        return std::make_shared<const Shapes>(std::move(shapes));
    };
    return !traces_rays(library->device()) ? failure(Cause::unsupported, "this device draws one plane alone, as it has no intersection function buffers")
                                           : make_rays(*library, stated, shapes.placed, shapes.earlier).transform(traced);
}

auto formed_shapes(const Library& library, std::span<const material_shape> stated, const std::shared_ptr<const Shapes>& held, std::vector<Held_bake>& bakes, const Progress& progress)
    -> std::expected<std::shared_ptr<const Shapes>, Failure> {
    const auto former = data::outcomes::borrowed(held.get());
    const auto edit = former.transform([](const Shapes& before) static { return before.edit + 1U; }).value_or(1U);
    const auto standing = former.transform([](const Shapes& before) static { return std::span<const Placed_shape>{before.placed}; }).value_or(std::span<const Placed_shape>{});
    const auto ordinals = numbered(stated);
    auto known = standing | std::views::transform(&Placed_shape::surfaces) | std::views::join | std::ranges::to<std::vector>();
    const auto former_of = [&](std::size_t index) -> std::optional<const Placed_shape&> {
        auto same = standing | std::views::filter([&](const Placed_shape& shape) { return shape.instance.object == stated[index].object; }) | std::views::drop(ordinals[index]);
        const auto found = same.begin();
        return found != same.end() ? std::optional<const Placed_shape&>{*found} : std::nullopt;
    };
    const auto place_of = [&](std::size_t index, std::size_t slot, const Surface_key& key) {
        const auto changed = former_of(index).transform([&](const Placed_shape& before) { return slot < before.surfaces.size() && before.surfaces[slot]->program != nullptr; }).value_or(false);
        return changed && key.domain != 0U ? std::optional{Bake_place{.object = stated[index].object, .ordinal = ordinals[index], .slot = slot, .domain = key.domain}} : std::nullopt;
    };
    const auto surfaced = [&](std::size_t index, const material_surface& surface, std::size_t slot) {
        const auto& shape = stated[index];
        const auto extent = extent_of(shape, surface);
        const auto key = surface_key(shape, surface, slot, extent);
        const auto found = std::ranges::find_if(known, [&](const auto& rows) { return rows->key.whole == key.whole; });
        const auto formed = [&] {
            const auto place = place_of(index, slot, key);
            return form_surface(library, shape, surface, extent, key, place, bakes, progress).transform([&](auto made) {
                known.push_back(made);
                return made;
            });
        };
        return found != known.end() ? std::expected<std::shared_ptr<const Surface_rows>, Failure>{*found} : formed();
    };
    const auto placed = [&](const auto& entry) {
        const auto& [position, shape] = entry;
        const auto index = static_cast<std::size_t>(position);
        const auto surfaces = data::outcomes::borrowed(shape.surfaces, shape.surface_count);
        const auto standing_at = [&](std::vector<std::shared_ptr<const Surface_rows>> formed) {
            const auto frame = frame_of(shape);
            const auto relief = relief_of(shape, *formed.front());
            Placed_shape made{
                .surfaces = std::move(formed),
                .materials = surfaces | std::views::transform(&material_surface::identity) | std::ranges::to<std::vector>(),
                .relief = relief,
                .fiber = shape.fiber,
                .instance = {
                    .frame = described(frame), .previous = described(frame), .object = shape.object, .cut = shape.cut, .changed = edit, .outward = std::copysign(1.0F, simd_determinant(frame.axes))
                }
            };
            made.key = form_key(shape, made.surfaces, relief, frame);
            std::ranges::for_each(former_of(index), [&](const Placed_shape& before) {
                const bool stays = std::ranges::equal(bytes(before.instance.frame), bytes(made.instance.frame));
                const bool same = before.key.shape == made.key.shape && std::ranges::equal(before.surfaces, made.surfaces) && before.materials == made.materials;
                made.instance.previous = stays ? before.instance.previous : before.instance.frame;
                made.instance.moved = stays ? before.instance.moved : edit;
                made.instance.changed = same ? before.instance.changed : edit;
            });
            return made;
        };
        const auto formed = [&] {
            return traverse(std::views::enumerate(surfaces), [&](const auto& row) {
                const auto& [slot, surface] = row;
                return surfaced(index, surface, static_cast<std::size_t>(slot)).transform_error(placed_at(std::format("shapes[{}].surfaces[{}]", index, slot)));
            });
        };
        return accepted(library, shape, std::format("shapes[{}]", index)).and_then(formed).transform(standing_at);
    };
    const auto assembled = [&](std::vector<Placed_shape> shapes) -> std::expected<std::shared_ptr<const Shapes>, Failure> {
        const bool flat = shapes.size() == 1U && shapes.front().relief.form == material_form_plane;
        Shapes made{
            .library = library.shared_from_this(),
            .placed = std::move(shapes),
            .edit = edit,
            .plane = {},
            .bounds = {},
            .rays = {},
            .earlier = former.transform([](const Shapes& before) static { return before.rays ? before.rays->forms : before.earlier; }).value_or(std::vector<std::shared_ptr<const Form>>{})
        };
        const auto level = [&](Tables tables) {
            made.plane = std::move(tables);
            made.bounds = flat_bounds(made.placed.front());
            return std::make_shared<const Shapes>(std::move(made));
        };
        return flat ? make_tables(library, made.placed, {}).transform(level) : with_rays(std::move(made), stated);
    };
    const auto stands = [](const Placed_shape& before, const Placed_shape& now) static {
        const auto told = [](const Placed_shape& shape) static { return digest_of(shape.fiber, shape.instance.object, shape.instance.cut, shape.instance.moved, shape.instance.changed).value(); };
        return told(before) == told(now);
    };
    const auto formed = [&] {
        auto shapes = traverse(std::views::enumerate(stated), placed);
        keep_within(bakes, stated, library);
        return std::move(shapes).and_then(
            [&](std::vector<Placed_shape> made) { return std::ranges::equal(standing, made, stands) ? std::expected<std::shared_ptr<const Shapes>, Failure>{held} : assembled(std::move(made)); });
    };
    return stated.empty() || stated.size() > UINT32_MAX / material_ray_kinds ? failure(Cause::invalid, "a scene needs one or more shapes") : formed();
}

// --- [LIGHTING]

auto supplied(metal_filtered_texture map) -> id<MTLTexture> _Nullable { return borrowed(std::bit_cast<void*>(static_cast<std::uintptr_t>(map.handle))); }

auto halved(id<MTLTexture> image) -> Command {
    return {.touched = {{.resource = image, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:image]; }};
}

auto leveled(const Library& library, Schedule& schedule, id<MTLTexture> image) -> std::expected<id<MTLTexture>, Failure> {
    const auto longest = static_cast<std::size_t>(std::max(image.width, image.height));
    const auto copied = [&](id<MTLTexture> made) { return schedule.copy(image, made).and_then([&] { return schedule.run(halved(made)); }).transform([&] { return made; }); };
    const auto shape = Shape{
        .format = image.pixelFormat,
        .extent = MTLSizeMake(image.width, image.height, 1U),
        .levels = static_cast<std::size_t>(std::bit_width(longest)),
        .usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget
    };
    return image.mipmapLevelCount > 1U || longest == 1U ? std::expected<id<MTLTexture>, Failure>{image} : texture(library.queue->memory(), shape).and_then(copied);
}

auto rows_of(const auto& list) { return data::outcomes::borrowed(list.first, list.count); }

auto usual_rig(const Library& library) -> material_light_rig {
    return library.catalog->record("material_light_rig")
        .transform([](const graphics::materials::Definition& listed) static {
            const void* const held = listed.presets.front().node->record;
            return *static_cast<const material_light_rig*>(held);
        })
        .value_or(material_light_rig{.backdrop = metal_studio_photographic, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}});
}

auto rig_key(const material_light_rig& rig) -> std::uint64_t {
    return digest_of(rig.panorama, rig.backdrop, rig.turn, rig.gain, rig.sun, rig.size, rig.side, rig.filtered_side, rig.lights.count, rig.masks.count)
        .add(std::as_bytes(rows_of(rig.lights)))
        .add(std::as_bytes(rows_of(rig.masks)))
        .add(std::as_bytes(rows_of(rig.emitters)))
        .value();
}

auto accepted(const Library& library, const material_light_rig& rig) -> std::expected<void, Failure> {
    const auto lights = rows_of(rig.lights);
    const auto masks = rows_of(rig.masks);
    const auto emitters = rows_of(rig.emitters);
    const auto largest = std::bit_floor(library.longest_side());
    const auto most = std::to_underlying(metal_most_lamps) - static_cast<std::uint32_t>(rig.panorama != nullptr);
    const auto limited = [](std::uint32_t length) static { return std::format("takes a list of up to {}", length); };
    const auto powered = std::format("takes a power of 2 up to {}", largest);
    const auto spectral = std::format("names a spectrum past the {} of the rig", emitters.size());
    const auto readable = [&](id<MTLTexture> _Nullable image, std::string_view control) {
        return Rule{.holds = image == nil || library.accepts(image, MTLTextureUsageShaderRead), .reason = "must be a readable texture on the device of the library", .control = control};
    };
    const auto sided = [&](std::uint32_t side, std::uint32_t least) { return std::has_single_bit(side) && side >= least && side <= largest; };
    const auto lit = [&](const auto& entry) {
        const auto& [index, light] = entry;
        const auto place = std::format("lights[{}]", index);
        return valid(
            {readable(supplied(light.picture), place + ".picture"),
                readable(supplied(light.profile), place + ".profile"),
                {.holds = light.emitter <= emitters.size(), .reason = spectral, .control = place + ".emitter"}});
    };
    const auto pictured = [&](const auto& entry) {
        const auto& [index, mask] = entry;
        return valid({readable(supplied(mask.picture), std::format("masks[{}].picture", index))});
    };
    return valid({{.holds = sided(rig.side, 1U), .reason = powered, .control = "side"},
                     {.holds = sided(rig.filtered_side, 1U << filtered_levels), .reason = powered, .control = "filtered_side"},
                     {.holds = lights.size() == rig.lights.count && lights.size() <= most, .reason = limited(most), .control = "lights"},
                     {.holds = masks.size() == rig.masks.count && masks.size() <= light_most_masks, .reason = limited(std::to_underlying(light_most_masks)), .control = "masks"},
                     {.holds = emitters.size() == rig.emitters.count, .reason = "counts spectra and gives none", .control = "emitters"},
                     {.holds = rig.size >= 0.0F && std::isfinite(rig.size), .reason = "takes a finite length, or 0 for that of the scene", .control = "size"},
                     {.holds = rig.sun >= 0.0F && std::isfinite(rig.sun), .reason = "takes a finite factor, or 0 for that of a clear sky", .control = "sun"},
                     readable(borrowed(rig.panorama), "panorama")})
        .and_then([&] { return each(std::views::enumerate(lights), lit); })
        .and_then([&] { return each(std::views::enumerate(masks), pictured); });
}

auto sun_in(std::span<const material_sky_cell> cells, std::span<const material_sun_ring> rings) -> std::optional<Panorama_sun> {
    const auto ring = [](std::size_t at) static { return ring_breadth * (static_cast<float>(at) + 0.5F); };
    const auto summed = [](auto range, auto value) static { return std::ranges::fold_left(range | std::views::transform(value), decltype(value(0UZ)){}, std::plus{}); };
    const auto peak = rings.front().brightness;
    const auto bright = std::ranges::distance(rings.first(rings.size() - 2U) | std::views::take_while([&](const material_sun_ring& at) { return at.brightness >= whole_share * peak; }));
    const auto outer = std::max(static_cast<std::size_t>(bright), 1UZ);
    const auto fallen = (rings[outer - 1U].brightness - whole_share * peak) / std::max(rings[outer - 1U].brightness - rings[outer].brightness, std::numeric_limits<float>::min());
    const auto radius = ring(outer - 1U) + ring_breadth * fallen;
    const auto cut = std::max(static_cast<std::size_t>(std::min(static_cast<float>(rings.size() - 1U), sun_margin * std::max(radius, 0.0F) / ring_breadth)), least_cut);
    const auto& around = rings[cut];
    const auto weight = [&](std::size_t at) { return 2.0F * std::numbers::pi_v<float> * std::sin(ring(at)) * ring_breadth; };
    const auto within = std::views::indices(cut);
    const auto irradiance = summed(within, [&](std::size_t at) { return simd_float3{weight(at) * simd_max(loaded(rings[at].radiance) - loaded(around.radiance), simd_float3(0.0F))}; });
    const auto light = summed(within, [&](std::size_t at) { return weight(at) * std::max(rings[at].brightness - around.brightness, 0.0F); });
    const auto lean = summed(within, [&](std::size_t at) { return simd_float3{weight(at) * std::sin(ring(at)) * loaded(rings[at].lean)}; });
    const auto toward = simd_normalize(loaded(rings.front().toward) + lean / std::max(light, std::numeric_limits<float>::min()));
    const auto height = std::asin(std::clamp(toward.z, -1.0F, 1.0F));
    const auto rivals = [&](const material_sky_cell& at) { return at.toward.z > 0.0F && simd_dot(loaded(at.toward), toward) < std::cos(sun_apart) && at.brightest > whole_share * peak; };
    const auto alone = [&] { return std::ranges::none_of(cells, rivals); };
    const auto clear = [&] {
        const auto open = [&](const material_sky_cell& at) { return std::abs(std::asin(std::clamp(at.toward.z, -1.0F, 1.0F)) - height) > sun_apart; };
        const auto sky = std::ranges::fold_left(
            cells | std::views::filter(open), simd_float2(0.0F), [](simd_float2 sum, const material_sky_cell& at) static { return simd_float2{sum + simd_float2{at.level, at.share}}; });
        const auto air = 1.0F / (toward.z + 0.50572F * std::pow(height * 180.0F / std::numbers::pi_v<float> + 6.07995F, -1.6364F));
        const auto beam = 127.5F * simd_float3{1.093F * std::exp(-0.174F * air), 0.994F * std::exp(-0.219F * air), 0.958F * std::exp(-0.336F * air)};
        return simd_float3{beam * (sky.x / std::max(sky.y, std::numeric_limits<float>::min()) / (0.8F + 15.5F * std::sqrt(toward.z)))};
    };
    const auto found = [&] {
        return Panorama_sun{
            .toward = toward,
            .radius = std::max(radius, sun_radius),
            .irradiance = irradiance,
            .clear = clear(),
            .patch = {.toward = stored(toward), .radius = ring_breadth * static_cast<float>(cut), .radiance = around.radiance}
        };
    };
    return toward.z > 0.0F && radius <= widest_sun && peak > sun_contrast * around.brightness && alone() ? std::optional{found()} : std::nullopt;
}

auto sun_lamp(const Panorama_sun& sun, const material_light_rig& rig) -> metal_light {
    const auto turn = simd_float4{rig.turn.x, rig.turn.y, rig.turn.z, rig.turn.w};
    const auto toward = simd_length_squared(turn) > 0.0F ? simd_act(simd_inverse(simd_normalize(simd_quaternion(turn))), sun.toward) : sun.toward;
    const auto radius = rig.sun > 0.0F ? sun.radius : sun_radius;
    const auto light = simd_float3{rig.sun > 0.0F ? rig.sun * loaded(rig.gain) * sun.irradiance : shading_transformed(rec709_gamut.to_xyz, rig.gain).y * sun.clear};
    return metal_light_facing(metal_light_shape_distant, stored(toward), radius, stored(light));
}

auto read_panorama(const Library& library, id<MTLTexture> image) -> std::expected<Panorama, Failure> {
    Storing storing{.memory = library.queue->memory()};
    const auto halvings = static_cast<std::uint32_t>(std::max(std::bit_width(image.height - 1UZ) - std::bit_width(material_sky_rows - 1UZ), 0));
    const auto level = image.mipmapLevelCount > 1U ? std::min(halvings, static_cast<std::uint32_t>(image.mipmapLevelCount) - 1U) : halvings;
    const auto rows = std::max(image.height >> level, 1UZ);
    const auto count = static_cast<std::uint32_t>(material_sky_sectors * rows);
    const id<MTLBuffer> cells = storing.room<material_sky_cell>(count, MTLResourceStorageModeShared);
    const id<MTLBuffer> rings = storing.room<material_sun_ring>(material_sun_rings, MTLResourceStorageModeShared);
    const auto encoded = [&](Schedule& schedule) {
        return leveled(library, schedule, image).and_then([&](id<MTLTexture> ready) {
            const std::array searches{
                Pass{
                    .kernel = {.name = "material_sky_search"},
                    .grid = MTLSizeMake(material_sky_sectors, rows, 1U),
                    .textures = {ready},
                    .arguments = {{.slot = 0U, .value = Range{.buffer = cells}}, {.slot = 1U, .value = bytes(level)}}
                },
                Pass{
                    .kernel = {.name = "material_sun_measure"},
                    .grid = MTLSizeMake(material_sun_rings, 1U, 1U),
                    .textures = {ready},
                    .arguments = {
                        {.slot = 0U, .value = Range{.buffer = cells}}, {.slot = 1U, .value = bytes(count)}, {.slot = 2U, .value = bytes(ring_breadth)}, {.slot = 3U, .value = Range{.buffer = rings}}
                    }
                }
            };
            return schedule.run(std::span<const Pass>{searches}).transform([&] { return ready; });
        });
    };
    return std::move(storing.outcome).and_then([&] { return library.queue->submit(encoded); }).transform([&](id<MTLTexture> ready) {
        return Panorama{
            .image = ready,
            .sun = sun_in(data::outcomes::borrowed(static_cast<const material_sky_cell*>(cells.contents), count),
                data::outcomes::borrowed(static_cast<const material_sun_ring*>(rings.contents), material_sun_rings))
        };
    });
}

auto surround(const Library& library, const material_light_rig& rig, Surrounding_maps maps) -> std::expected<Surrounding_maps, Failure> {
    const metal_environment measured{.radiance = {handle(maps.radiance)}, .filtered = {handle(maps.filtered)}, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
    const auto softened = [&](Schedule& schedule, std::size_t level) {
        const std::array place{static_cast<std::uint32_t>(level), static_cast<std::uint32_t>(filtered_levels)};
        return schedule.run(Pass{
            .kernel = {.name = "material_environment_filter"},
            .grid = square(rig.filtered_side >> level),
            .textures = {levels_of(maps.filtered, level)},
            .arguments = {{.slot = 0U, .value = bytes(measured)}, {.slot = 1U, .value = bytes(place)}},
            .reached = {maps.radiance}
        });
    };
    const auto mapped = [&](const Panorama& panorama) {
        maps.sun = panorama.sun;
        const auto patch = maps.sun.transform([](const Panorama_sun& sun) static { return sun.patch; }).value_or(material_sky_patch{});
        return library.queue->submit([&](Schedule& schedule) {
            return schedule
                .run(Pass{
                    .kernel = {.name = "material_environment_map"},
                    .grid = square(rig.side),
                    .textures = {levels_of(maps.radiance, 0U), panorama.image},
                    .arguments = {{.slot = 0U, .value = bytes(rig.backdrop)}, {.slot = 1U, .value = bytes(patch)}}
                })
                .and_then([&] { return schedule.run(halved(maps.radiance)); })
                .and_then([&] { return each(std::views::indices(filtered_levels), [&](std::size_t level) { return softened(schedule, level); }); });
        });
    };
    const auto read = filled(maps.panorama).transform([&](id<MTLTexture> image) { return read_panorama(library, image); });
    return read.value_or(std::expected<Panorama, Failure>{}).and_then(mapped).transform([&] { return maps; });
}

auto make_lighting(const Library& library, const material_light_rig& wanted, const std::shared_ptr<const Lighting>& former) -> std::expected<std::shared_ptr<const Lighting>, Failure> {
    auto rig = wanted;
    rig.side = wanted.side != 0U ? wanted.side : usual_side;
    rig.filtered_side = wanted.filtered_side != 0U ? wanted.filtered_side : usual_filtered_side;
    const auto key = rig_key(rig);
    const auto surroundings = digest_of(rig.panorama, rig.backdrop, rig.side, rig.filtered_side).value();
    const auto opened = [&] {
        Storing storing{.memory = library.queue->memory()};
        const auto map = [&](std::uint32_t side, std::size_t levels) { return storing.image({.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
        const Surrounding_maps maps{
            .key = surroundings,
            .panorama = borrowed(rig.panorama),
            .sun = std::nullopt,
            .radiance = map(rig.side, static_cast<std::size_t>(std::bit_width(rig.side))),
            .filtered = map(rig.filtered_side, filtered_levels)
        };
        return std::move(storing.outcome).and_then([&] { return surround(library, rig, maps); });
    };
    const auto lit = [&](const Surrounding_maps& maps) {
        const auto lighting = std::make_shared<Lighting>(Lighting{
            .key = key,
            .rig = rig,
            .lights = rows_of(rig.lights) | std::ranges::to<std::vector>(),
            .masks = rows_of(rig.masks) | std::ranges::to<std::vector>(),
            .emitters = rows_of(rig.emitters) | std::ranges::to<std::vector>(),
            .sources = rows_of(rig.emitters) | std::views::transform([](const lamp_emitter& emitter) static {
                return lamp_source{.emitter = emitter, .rendering = shading_lamp_rendering(emitter)};
            }) | std::ranges::to<std::vector>(),
            .textures = {},
            .reached = {maps.radiance, maps.filtered},
            .maps = maps,
            .environment = {.radiance = {handle(maps.radiance)}, .filtered = {handle(maps.filtered)}, .turn = rig.turn, .gain = rig.gain}
        });
        lighting->rig.lights.first = lighting->lights.data();
        lighting->rig.masks.first = lighting->masks.data();
        lighting->rig.emitters.first = lighting->emitters.data();
        const auto known = former != nullptr ? std::span<const Leveled_texture>{former->textures} : std::span<const Leveled_texture>{};
        std::set<id<MTLTexture> _Nullable> given{};
        std::ranges::for_each(lighting->lights, [&](const metal_light& light) { given.insert_range(std::array{supplied(light.picture), supplied(light.profile)}); });
        std::ranges::for_each(lighting->masks, [&](const light_mask& mask) { given.insert(supplied(mask.picture)); });
        given.erase(nil);
        const auto encoded = [&](Schedule& schedule) {
            return each(given, [&](id<MTLTexture> image) {
                const auto held = std::ranges::find(known, image, &Leveled_texture::given);
                return (held != known.end() ? std::expected<id<MTLTexture>, Failure>{held->ready} : leveled(library, schedule, image)).transform([&](id<MTLTexture> ready) {
                    lighting->textures.push_back({.given = image, .ready = ready});
                    lighting->reached.push_back(ready);
                });
            });
        };
        return library.queue->submit(encoded).transform([&] { return std::shared_ptr<const Lighting>{lighting}; });
    };
    const auto relit = [&] {
        const bool stays = former != nullptr && former->maps.key == surroundings;
        return (stays ? std::expected<Surrounding_maps, Failure>{former->maps} : opened()).and_then(lit);
    };
    return former != nullptr && former->key == key ? std::expected<std::shared_ptr<const Lighting>, Failure>{former} : accepted(library, rig).and_then(relit);
}

// --- [CAMERA]

auto usable(const shading_camera_view& view) -> bool {
    const auto volume = simd_determinant(std::bit_cast<simd_float4x4>(view.camera.view_to_world));
    auto lens = view.camera.lens;
    lens.width = std::max(lens.width, 1U);
    lens.height = std::max(lens.height, 1U);
    return std::isfinite(volume) && volume != 0.0F && lens.kind <= shading_camera_projection_panini && shading_camera_exists(lens);
}

auto codes_depth(const shading_camera_view& view) -> bool { return view.depth.scale != 0.0F && std::isfinite(view.depth.scale) && std::isfinite(view.depth.offset); }

auto sized(shading_camera_view view, MTLSize size) -> shading_camera_view {
    view.camera.lens.width = static_cast<std::uint32_t>(size.width);
    view.camera.lens.height = static_cast<std::uint32_t>(size.height);
    return view;
}

auto framed(const material_bounds& bounds, const material_view& view, float aspect) -> shading_camera_view {
    constexpr packed_float3 upright{0.0F, 0.0F, 1.0F};
    const auto given = [=](packed_float3 heading) { return simd_length_squared(loaded(heading)) > 0.0F ? heading : upright; };
    const auto low = loaded(bounds.least);
    const auto high = loaded(bounds.most);
    const auto middle = simd_mix(low, high, simd_float3(0.5F));
    const auto radius = std::max(0.5F * simd_distance(low, high), least_radius);
    const auto toward = simd_normalize(loaded(given(view.toward)));
    const bool parallel = !(view.distance > 0.0F);
    const auto away = radius * (parallel ? 2.0F : std::max(view.distance, least_distance));
    const auto eye = middle + away * toward;
    auto camera = shading_camera_look_at(stored(eye), stored(middle), given(view.up), {.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear});
    const auto axis = [&](std::size_t at) { return simd_float3{camera.view_to_world.rows[at].x, camera.view_to_world.rows[at].y, camera.view_to_world.rows[at].z}; };
    const auto reach = [&](std::uint32_t at) {
        const auto offset = simd_float3{(at & 1U) != 0U ? high.x : low.x, (at & 2U) != 0U ? high.y : low.y, (at & 4U) != 0U ? high.z : low.z} - eye;
        return std::max(std::abs(simd_dot(offset, axis(0U))) / aspect, std::abs(simd_dot(offset, axis(1U)))) / (parallel ? 1.0F : -simd_dot(offset, toward));
    };
    const auto height = 2.0F * (view.share > 0.0F ? view.share : 1.0F) * std::ranges::max(std::views::indices(8U) | std::views::transform(reach));
    camera.lens.size = {aspect * height, height};
    return {.camera = camera, .depth = parallel ? shading_camera_depth{.scale = -2.0F * away, .offset = 2.0F * away} : shading_camera_depth{.scale = depth_span / away, .reciprocal = 1U}};
}

// --- [LAMPS]

auto lamps_of(const Lighting& lighting, const material_bounds& bounds, const graphics::scheduling::Memory& memory) -> std::expected<Lamps, Failure> {
    const auto low = loaded(bounds.least);
    const auto high = loaded(bounds.most);
    const bool stands = lighting.rig.size > 0.0F;
    const auto size = stands ? lighting.rig.size : std::max(simd_reduce_max(high - low), least_radius);
    const auto middle = stands ? simd_float3(0.0F) : simd_mix(low, high, simd_float3(0.5F));
    const auto readied = [&](metal_filtered_texture map) {
        const auto known = std::ranges::find(lighting.textures, supplied(map), &Leveled_texture::given);
        return metal_filtered_texture{.handle = known != lighting.textures.end() ? handle(known->ready) : 0U};
    };
    const auto placed = [&](auto held) {
        held.picture = readied(held.picture);
        held.center = stored(size * loaded(held.center) + middle);
        held.across = stored(size * loaded(held.across));
        held.up = stored(size * loaded(held.up));
        return held;
    };
    const auto masks = lighting.masks | std::views::transform(placed) | std::ranges::to<std::vector>();
    return buffer(memory, std::as_bytes(std::span{masks})).transform([&](id<MTLBuffer> table) {
        const auto lit = [&](const metal_light& light) {
            auto lamp = placed(light);
            lamp.profile = readied(light.profile);
            lamp.center = light.shape == metal_light_shape_distant ? light.center : lamp.center;
            lamp.masks = table.gpuAddress;
            lamp.mask_count = static_cast<std::uint32_t>(masks.size());
            return lamp;
        };
        auto lamps = lighting.lights | std::views::transform(lit) | std::ranges::to<std::vector>();
        lamps.append_range(lighting.maps.sun.transform([&](const Panorama_sun& sun) { return lit(sun_lamp(sun, lighting.rig)); }));
        const auto count = static_cast<std::uint32_t>(lamps.size());
        lamps.resize(std::max(lamps.size(), 1UZ));
        auto records = std::as_bytes(std::span{lamps}) | std::ranges::to<std::vector>();
        records.append_range(std::as_bytes(std::span{lighting.sources}));
        return Lamps{.records = std::move(records), .count = count, .masks = table};
    });
}

// --- [PASSES]

auto planes_of(const material_picture& picture) -> std::array<id<MTLTexture> _Nullable, plane_count> {
    std::array<id<MTLTexture> _Nullable, plane_count> planes{};
    const auto stated = std::bit_cast<std::array<void*, sizeof(material_picture) / sizeof(void*)>>(picture);
    std::ranges::transform(stated | std::views::take(plane_count), planes.begin(), borrowed);
    return planes;
}

auto traced_kernel() -> Kernel { return {.name = "material_traced", .reachable = {"material_path_opening", "material_shadow_cutout", "material_shadow_pane"}}; }

auto shaded_kernel() -> Kernel { return {.name = "material_shaded", .reachable = {"material_path_opening"}}; }

auto openings_of(const Library& library, const Rays& rays, const Kernel& kernel, const Progress& progress) -> std::expected<id<MTLBuffer>, Failure> {
    const auto tabled = [&](id<MTLComputePipelineState> pipeline) -> std::expected<id<MTLBuffer>, Failure> {
        const auto entries =
            kernel.reachable | std::views::transform([&](const std::string& name) { return [pipeline functionHandleWithName:@(name.c_str())].gpuResourceID; }) | std::ranges::to<std::vector>();
        const auto table =
            rays.panes
            | std::views::transform([&](bool clear) { return std::array<MTLResourceID, material_ray_kinds>{entries.front(), entries[std::min(clear ? 2UZ : 1UZ, entries.size() - 1U)]}; })
            | std::views::join
            | std::ranges::to<std::vector>();
        const bool linked = std::ranges::all_of(entries, [](MTLResourceID entry) static { return std::bit_cast<std::uint64_t>(entry) != 0U; });
        return linked ? buffer(library.queue->memory(), std::as_bytes(std::span{table})) : failure(Cause::unsupported, "a kernel of the scene links no openings");
    };
    return library.queue->prepare(std::span{&kernel, 1UZ}, data::outcomes::borrowed(progress.cancelled)).and_then([&] { return library.queue->pipeline(kernel); }).and_then(tabled);
}

auto arguments_of(const Drawing& drawing, const material_path_view& view, id<MTLBuffer> _Nullable openings, id<MTLBuffer> _Nullable held) -> std::vector<Argument> {
    const auto& shapes = *drawing.shapes;
    const auto traced = [&] {
        const MTLIntersectionFunctionBufferArguments linked{
            .intersectionFunctionBuffer = openings.gpuAddress, .intersectionFunctionBufferSize = openings.length, .intersectionFunctionStride = sizeof(MTLResourceID)
        };
        return std::vector<Argument>{{.slot = 0U, .value = shapes.rays->instances}, {.slot = 1U, .value = Range{.buffer = shapes.rays->tables.record}}, {.slot = 4U, .value = bytes(linked)}};
    };
    const auto flat = [&] { return std::vector<Argument>{{.slot = 1U, .value = Range{.buffer = shapes.plane->record}}, {.slot = 6U, .value = bytes(shapes.placed.front().relief)}}; };
    auto arguments = openings != nil ? traced() : flat();
    arguments.append_range(std::vector<Argument>{{.slot = 2U, .value = bytes(view)}, {.slot = 3U, .value = drawing.lamps.records}});
    arguments.append_range(filled(held) | std::views::transform([](id<MTLBuffer> table) static { return Argument{.slot = 5U, .value = Range{.buffer = table}}; }));
    return arguments;
}

auto gathered(std::uint32_t samples, const Progress& progress, auto draw) -> std::expected<std::uint32_t, Failure> {
    return data::outcomes::iterate(0U, [&](std::uint32_t done) -> std::expected<std::optional<std::uint32_t>, Failure> {
        const bool ends = done == samples || stopped(data::outcomes::borrowed(progress.cancelled));
        return ends ? std::expected<std::optional<std::uint32_t>, Failure>{std::nullopt} : draw(done).transform([&] { return std::optional{done + 1U}; });
    });
}

auto shade(const Drawing& drawing,
    Schedule& schedule,
    const material_path_view& first,
    id<MTLBuffer> _Nullable openings,
    const std::vector<id<MTLTexture> _Nullable>& planes,
    id<MTLBuffer> _Nullable corners = nil) -> std::expected<void, Failure> {
    const bool lit = planes.front() != nil;
    const auto rounds = lit ? std::max((first.light_count + material_shaded_lamps - 1U) / material_shaded_lamps, 1U) : 1U;
    return each(std::views::indices(rounds), [&](std::uint32_t round) {
        auto view = first;
        view.round = round;
        view.rounds = rounds;
        const auto& lens = view.view.camera.lens;
        return schedule.run(Pass{
            .kernel = openings != nil ? shaded_kernel() : Kernel{.name = "material_shaded_plane"},
            .grid = MTLSizeMake(lens.width, lens.height, 1U),
            .textures = planes,
            .arguments = arguments_of(drawing, view, openings, corners),
            .reached = drawing.reached
        });
    });
}

auto trace(Drawing& drawing, Schedule& schedule, const material_path_view& first, std::uint32_t samples, const std::vector<id<MTLTexture> _Nullable>& planes, const Progress& progress = {})
    -> std::expected<std::uint32_t, Failure> {
    const auto& library = *drawing.shapes->library;
    const auto& lens = first.view.camera.lens;
    const auto pieces = [](std::size_t length, std::size_t piece) static { return (length + piece - 1U) / piece; };
    const auto capacity = std::min<std::uint64_t>(library.room(), library.device().maxBufferLength) / sizeof(material_path);
    const auto full = static_cast<std::size_t>(std::min<std::uint64_t>(capacity, material_stored_paths)) / lens.width;
    const auto surfaces = std::size_t{first.bounces} + 2U;
    const auto steps = drawing.shapes->scatters() ? 2U * surfaces + first.scatterings : surfaces;
    const auto rounds = pieces(steps, material_path_steps);
    const auto height = std::size_t{lens.height};
    const auto rows = rounds == 1U ? height : std::min(height, full >= traced_side ? full / traced_side * traced_side : full);
    const auto strips = pieces(height, std::max(rows, 1UZ));
    const auto length = sizeof(material_path) * (rounds > 1U ? lens.width * rows : 1U);
    const auto traced = [&](std::uint32_t sample, std::size_t index) {
        const auto row = index / rounds * rows;
        auto view = first;
        view.frame += sample;
        view.row = static_cast<std::uint32_t>(row);
        view.round = static_cast<std::uint32_t>(index % rounds);
        view.rounds = static_cast<std::uint32_t>(rounds);
        return schedule.run(Pass{
            .kernel = traced_kernel(),
            .grid = MTLSizeMake(lens.width, std::min(rows, height - row), 1U),
            .origin = MTLSizeMake(0U, row, 0U),
            .textures = planes,
            .arguments = arguments_of(drawing, view, drawing.traced_openings, drawing.paths),
            .reached = drawing.reached,
            .group = square(traced_side),
            .weight = static_cast<double>(rays_at_surface * std::min(steps, std::size_t{material_path_steps}))
        });
    };
    const auto stored = [&]() -> std::expected<void, Failure> {
        const auto keep = [&](id<MTLBuffer> made) { drawing.paths = made; };
        return drawing.paths.length >= length ? std::expected<void, Failure>{} : buffer(library.queue->memory(), length).transform(keep);
    };
    return rows == 0U ? failure(Cause::out_of_memory, "a row of paths does not fit in device memory") : stored().and_then([&] {
        return gathered(samples, progress, [&](std::uint32_t sample) { return each(std::views::indices(strips * rounds), [&](std::size_t index) { return traced(sample, index); }); });
    });
}

// --- [FORMING_PIXELS]

auto surfaces_of(const Shapes& shapes) -> std::vector<std::shared_ptr<const Surface_rows>> {
    const auto parted = [&](const auto& entry) {
        const auto& [index, shape] = entry;
        const auto shown = [&shape](const Section& section) { return shape.surfaces[section.surface]; };
        return shapes.rays ? shapes.rays->forms[static_cast<std::size_t>(index)]->sections | std::views::transform(shown) | std::ranges::to<std::vector>() : std::vector{shape.surfaces.front()};
    };
    return std::views::enumerate(shapes.placed) | std::views::transform(parted) | std::views::join | std::ranges::to<std::vector>();
}

auto sampler_for(material_scene& scene, std::span<const std::shared_ptr<const Surface_rows>> standing, const std::shared_ptr<const Surface_rows>& surface, std::size_t count)
    -> std::expected<std::reference_wrapper<material_sampler>, Failure> {
    constexpr auto most = std::uint64_t{1U} << 28U;
    auto& held = scene.samplers;
    const auto known = std::ranges::find(held, surface, &Held_sampler::surface);
    const auto fits = [&](const Held_sampler& row) {
        return !std::ranges::contains(standing, row.surface) && row.surface->key.domain == surface->key.domain && row.surface->extent.x == surface->extent.x;
    };
    const auto own = std::ranges::find_if(held, [&](const Held_sampler& row) { return fits(row) && row.surface->source->owner == surface->source->owner; });
    const auto idle = own != held.end() ? own : std::ranges::find_if(held, fits);
    const auto edited = [&] {
        return graphics::materials::edit_sampler(*idle->sampler, *surface->source, idle->surface->key.around != surface->key.around).transform([&] {
            idle->surface = surface;
            return std::ref(*idle->sampler);
        });
    };
    const auto opened = [&] {
        const auto room = static_cast<std::uint64_t>(static_cast<double>(held_share) * static_cast<double>(scene.library->room())) / count;
        return graphics::materials::open_sampler(*surface->source, std::min(room, most), scheduling_pace_shared).transform([&](auto made) {
            return std::ref(*held.emplace_back(Held_sampler{.surface = surface, .sampler = std::move(made)}).sampler);
        });
    };
    return known != held.end() ? std::expected<std::reference_wrapper<material_sampler>, Failure>{std::ref(*known->sampler)} : idle != held.end() ? edited() : opened();
}

auto form_picture(material_scene& scene, const Drawing& drawing, const material_shot& shot, const Formed_picture& former) -> std::expected<Formed_picture, Failure> {
    const auto& shapes = *drawing.shapes;
    const auto standing = surfaces_of(shapes);
    const auto distinct = standing | std::views::filter(&Surface_rows::forms) | std::ranges::to<std::set>();
    const auto mask = std::ranges::fold_left(distinct | std::views::transform([](const auto& surface) static { return surface->row_mask; }), std::uint64_t{}, std::bit_or{});
    auto digest = digest_of(shot.view, drawing.size);
    std::ranges::for_each(shapes.placed, [&](const Placed_shape& shape) { digest.add(digest_of(shape.key.shape, shape.instance.frame).value()); });
    const auto contents = digest.value() | 1U;
    Storing storing{.memory = scene.library->queue->memory()};
    const auto image = [&](MTLPixelFormat format, std::size_t slices = 0U) { return storing.image({.format = format, .extent = drawing.size, .slices = slices}); };
    const auto formed = [&] {
        const id<MTLTexture> places = image(MTLPixelFormatRGBA32Float);
        const id<MTLTexture> steps = image(MTLPixelFormatRGBA16Float);
        const id<MTLTexture> parts = image(MTLPixelFormatR32Uint);
        const id<MTLTexture> rows = image(MTLPixelFormatRGBA32Float, static_cast<std::size_t>(std::popcount(mask)));
        const id<MTLBuffer> corners = storing.copy(standing | std::views::transform([](const auto& surface) static {
            return surface->forms() ? packed_float3{surface->source->domain.placement.origin.x, surface->source->domain.placement.origin.y, 1.0F} : packed_float3{};
        }) | std::ranges::to<std::vector>());
        const auto seen = [&] {
            const material_path_view view{
                .environment = drawing.lighting->environment, .view = sized(shot.view, drawing.size), .centered = 1U, .seed = shot.sampling.seed, .exterior_ior = shot.sampling.exterior_ior
            };
            std::vector<id<MTLTexture> _Nullable> planes(plane_count);
            planes.append_range(std::array{places, steps, parts});
            return scene.library->queue->submit([&](Schedule& schedule) { return shade(drawing, schedule, view, shapes.plane ? nil : drawing.shaded_openings, planes, corners); });
        };
        const auto sampled = [&](const std::shared_ptr<const Surface_rows>& surface) {
            const auto& owner = surface->source->owner;
            const auto objects =
                std::views::indices(static_cast<std::uint32_t>(standing.size()))
                | std::views::filter([&](std::uint32_t slot) { return standing[slot] == surface; })
                | std::views::transform([&](std::uint32_t slot) { return material_sampled_object{.slot = slot, .object = owner.object, .instance = owner.instance, .face = owner.face}; })
                | std::ranges::to<std::vector>();
            const material_points points{
                .places = (__bridge void*)places,
                .steps = (__bridge void*)steps,
                .slots = (__bridge void*)parts,
                .objects = objects.data(),
                .object_count = objects.size(),
                .contents = contents,
            };
            return sampler_for(scene, standing, surface, distinct.size()).and_then([&](material_sampler& sampler) {
                return graphics::materials::form_rows(sampler, points, rows, mask, drawing.progress);
            });
        };
        const std::unique_lock forming{scene.forming};
        return storing.outcome.and_then(seen).and_then([&] { return each(distinct, sampled); }).transform([&] {
            std::erase_if(scene.samplers, [&](const Held_sampler& row) { return !std::ranges::contains(standing, row.surface); });
            return Formed_picture{.contents = contents, .edit = shapes.edit, .held = mask, .rows = rows, .parts = parts};
        });
    };
    const bool stands = former.contents == contents && former.edit == shapes.edit;
    return mask == 0U || stands ? std::expected<Formed_picture, Failure>{stands ? former : Formed_picture{}} : formed();
}

// --- [DENOISING]

auto same(MTLSize first, MTLSize second) -> bool { return first.width == second.width && first.height == second.height; }

auto settled(scheduling_status status, NSError* _Nullable error) -> std::expected<void, Failure> {
    return status == scheduling_status_done ? std::expected<void, Failure>{} : failure(error, "a denoised picture", static_cast<Cause>(status));
}

auto filters(id<MTLDevice> device, const shading_camera_view& view) -> bool {
    const auto matrices = shading_camera_matrices_of(view);
    return reconstruction_support_read(device).denoised_enlargement.metal4 == 0U || matrices.exact == 0U || matrices.stores_depth == 0U;
}

auto resized(const Library& library, material_scene::Denoiser held, MTLSize traced, MTLSize shown, bool filters) -> std::expected<material_scene::Denoiser, Failure> {
    const auto device = library.device();
    const bool scales = reconstruction_support_read(device).temporal_enlargement.metal4 != 0U;
    std::vector<std::pair<history_role, MTLPixelFormat>> stated{
        {history_role_light, MTLPixelFormatRGBA32Float},
        {history_role_normal, MTLPixelFormatRGBA16Float},
        {history_role_diffuse_albedo, MTLPixelFormatRGBA16Float},
        {history_role_specular_albedo, MTLPixelFormatRGBA16Float},
        {history_role_depth, MTLPixelFormatR32Float},
        {history_role_motion, filters ? MTLPixelFormatRGBA16Float : MTLPixelFormatRG16Float},
        {history_role_roughness, MTLPixelFormatR16Float},
        {history_role_reflections, MTLPixelFormatR16Float},
        {history_role_changes, MTLPixelFormatR16Float}
    };
    const std::array filtered{std::pair{history_role_reflected, MTLPixelFormatRGBA16Float}, std::pair{history_role_picture, MTLPixelFormatRGBA16Float}};
    stated.append_range(filtered | std::views::take(filters ? filtered.size() : 0UZ));
    const auto plane = [](MTLPixelFormat format, MTLSize extent) static {
        return Transient{.content = Shape{.format = format, .extent = extent, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget}};
    };
    auto requests = stated | std::views::transform([&](const auto& row) { return plane(row.second, traced); }) | std::ranges::to<std::vector>();
    requests.append_range(std::views::repeat(plane(MTLPixelFormatRGBA16Float, shown), scales ? 1 : 0));
    const auto opened = [&] {
        reconstruction_scaler* made = nullptr;
        void* error = nullptr;
        const auto status = reconstruction_scaler_create(device, &made, &error);
        return settled(status, (__bridge_transfer NSError*)error).transform([&] { held.scaler = {made, reconstruction_scaler_destroy}; });
    };
    const auto placed = [&](const Transients& made) {
        std::ranges::for_each(std::views::indices(stated.size()), [&](std::size_t index) { held.planes[stated[index].first] = made.texture(index); });
        held.moving = made.texture(requests.size() - 1U);
        return std::move(held);
    };
    held = {.scaler = std::move(held.scaler), .frames = std::move(held.frames), .traced = traced, .shown = shown, .filters = filters};
    return (held.scaler != nullptr || !scales ? std::expected<void, Failure>{} : opened()).and_then([&] { return Transients::open(library.queue->memory(), requests); }).transform(placed);
}

auto denoise(Drawing& drawing, Schedule& schedule, const Moving_frame& frame, material_scene::Denoiser& denoiser) -> std::expected<void, Failure> {
    const auto& planes = denoiser.planes;
    const id<MTLTexture> output = drawing.planes.front();
    auto inside = frame.view;
    inside.corner = {};
    const auto planned = [&]<std::size_t Count>(scheduling_planner planner, const auto& record, MTLSize size, const std::array<id<MTLTexture>, Count>& images) {
        std::array<Bound, Count> resources{};
        scheduling_request request{.width = static_cast<std::uint32_t>(size.width), .height = static_cast<std::uint32_t>(size.height)};
        std::ranges::for_each(std::views::indices(Count), [&](std::size_t role) {
            resources[role].resource = images[role];
            request.held |= static_cast<std::uint64_t>(images[role] != nil && role + 1U < Count) << role;
        });
        const Operation operation{.planner = planner, .record = &record, .request = request, .resources = resources, .stream = &denoiser.frames};
        return drawing.shapes->library->queue->steps(std::span{&operation, 1UZ}).and_then([&](const auto& recording) {
            drawing.kept.push_back(recording.retained);
            return schedule.run(recording.steps);
        });
    };

    // --- [LIGHT]

    const auto lit = [&] {
        constexpr std::array guides{
            history_role_normal,
            history_role_diffuse_albedo,
            history_role_specular_albedo,
            history_role_depth,
            history_role_motion,
            history_role_roughness,
            history_role_reflections,
            history_role_changes
        };
        std::vector<id<MTLTexture> _Nullable> chosen(first_guide);
        chosen.append_range(guides | std::views::transform([&](history_role role) { return planes[role]; }));
        return shade(drawing, schedule, inside, drawing.shaded_openings, chosen).and_then([&] {
            return trace(drawing, schedule, inside, frame.samples, {planes[history_role_light], planes[history_role_reflected]});
        });
    };
    const auto filtered = [&] {
        auto history = frame_history_live;
        history.view = {.current = inside.view, .previous = inside.previous, .objects = 0U};
        return planned(planner_of<&reconstruction_history_plan>, history, denoiser.traced, planes);
    };

    // --- [ENLARGING]

    const auto enlarged = [&] {
        const reconstruction_guides guides{
            .diffuse_albedo = planes[history_role_diffuse_albedo],
            .specular_albedo = planes[history_role_specular_albedo],
            .normal = planes[history_role_normal],
            .roughness = planes[history_role_roughness],
            .reflections = planes[history_role_reflections]
        };
        const reconstruction_frame scaled{
            .color = planes[denoiser.filters ? history_role_picture : history_role_light],
            .output = denoiser.moving,
            .motion = planes[history_role_motion],
            .depth = planes[history_role_depth],
            .reactive = planes[history_role_changes],
            .guides = denoiser.filters ? nullptr : &guides,
            .view = inside.view,
            .reset = frame.follows ? 0U : 1U
        };
        auto outcome = std::expected<void, Failure>{};
        std::vector<Access> touched{{.resource = denoiser.moving, .written = true}};
        touched.append_range(
            planes | std::views::filter([](id<MTLTexture> plane) static { return plane != nil; }) | std::views::transform([](id<MTLTexture> plane) static { return Access{.resource = plane}; }));
        const Framework scaling{.touched = std::move(touched), .encode = [&](id<MTL4CommandBuffer> commands) {
                                    void* used = nullptr;
                                    void* error = nullptr;
                                    const auto status = reconstruction_scaler_encode(denoiser.scaler.get(), &scaled, commands, &used, &error);
                                    std::ranges::for_each(filled(used), [&](void* held) { drawing.kept.emplace_back(held, CFRelease); });
                                    outcome = settled(status, (__bridge_transfer NSError*)error);
                                }};
        return schedule.run(scaling).and_then([&] { return std::move(outcome); });
    };

    // --- [FINISHING]

    const auto led = [&] {
        const reconstruction_refinement refinement{
            .part = {.x = frame.view.corner.x, .y = frame.view.corner.y, .width = static_cast<std::uint32_t>(drawing.size.width), .height = static_cast<std::uint32_t>(drawing.size.height)},
            .jitter = inside.view.jitter,
            .frame = frame.rested.value_or(0U),
            .samples = static_cast<float>(frame.samples),
            .settled = static_cast<float>(frame.settled)
        };
        std::array<id<MTLTexture>, refinement_role_picture + 1U> images{};
        images[refinement_role_light] = frame.rested ? planes[history_role_light] : nil;
        images[refinement_role_moving] = denoiser.moving;
        images[refinement_role_picture] = output;
        return planned(planner_of<&reconstruction_refinement_plan>, refinement, MTLSizeMake(output.width, output.height, 1U), images);
    };
    return lit()
        .and_then([&](std::uint32_t) { return denoiser.filters ? filtered() : std::expected<void, Failure>{}; })
        .and_then([&] { return denoiser.scaler != nullptr ? enlarged() : std::expected<void, Failure>{}; })
        .and_then(led);
}

// --- [REQUIREMENTS]

auto takes_rays(const material_shot& shot) -> bool { return shot.sampling.method != material_method_shaded && shot.sampling.method != material_method_formed; }

auto takes(std::span<const material_shot> shots, material_method method) -> bool {
    return std::ranges::contains(shots, method, [](const material_shot& shot) static { return shot.sampling.method; });
}

auto accepted(const Library& library, std::span<const material_shot> shots, std::span<const id<MTLTexture> _Nullable, plane_count> planes) -> std::expected<void, Failure> {
    const id<MTLTexture> radiance = planes.front();
    const id<MTLTexture> reflected = planes[1];
    const id<MTLTexture> named = planes.back();
    const bool gathers = std::ranges::any_of(shots, [](const material_shot& shot) static { return shot.sampling.method != material_method_denoised; });
    const auto holds_light = [&](id<MTLTexture> plane) {
        const auto format = plane.pixelFormat;
        return library.accepts(plane, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
               && (format == MTLPixelFormatRGBA32Float || (format == MTLPixelFormatRGBA16Float && !takes(shots, material_method_traced)));
    };
    const auto written = [&](id<MTLTexture> plane) { return plane == nil || library.accepts(plane, MTLTextureUsageShaderWrite); };
    const auto matches = [&](id<MTLTexture> plane) { return plane == nil || (plane.width == radiance.width && plane.height == radiance.height); };
    const bool identified = named == nil || (library.accepts(named, MTLTextureUsageShaderWrite, MTLDataTypeUInt) && named.pixelFormat == MTLPixelFormatRG32Uint);
    const auto stated = [&](const auto& entry) {
        const auto& [index, shot] = entry;
        const auto& sampling = shot.sampling;
        const auto place = std::format("shots[{}]", index);
        const auto ruled = [&](bool holds, std::string_view reason) { return Rule{.holds = holds, .reason = reason, .control = place}; };
        const bool coded = shot.view.depth.scale != 0.0F && std::isfinite(shot.view.depth.scale) && std::isfinite(shot.view.depth.offset);
        const bool walks = sampling.bounces <= material_most_bounces && sampling.scatterings != 0U && sampling.scatterings <= material_most_scatterings;
        return valid(
            {ruled(sampling.method <= material_method_surfaces, "names no method"),
                ruled(usable(shot.view), "needs a camera at a finite place with a lens that states its own window"),
                ruled(sampling.samples != 0U && sampling.samples <= most_samples, "takes 1 to 65,536 samples"),
                ruled(walks, "takes up to 64 bounces and 1 to 256 scattering events"),
                ruled(sampling.scale >= 0.0F && std::isfinite(sampling.scale), "has a negative or endless scale"),
                ruled(coded || (planes[depth_plane] == nil && sampling.method != material_method_denoised), "codes no depth, which its picture needs"),
                ruled(sampling.settled < most_samples, "takes up to 65,535 samples to finish a picture at rest")});
    };
    return valid({{.holds = !shots.empty() && radiance != nil && radiance.width >= shots.size() && radiance.width % shots.size() == 0U,
                      .reason = "the picture takes one or more shots side by side, each of one width"},
                     {.holds = radiance.device == library.device(), .reason = "the picture and the scene use different devices"},
                     {.holds = reflected == nil || !takes(shots, material_method_denoised), .cause = Cause::unsupported, .reason = "a denoised picture keeps no mirrored light apart"},
                     {.holds = (gathers ? holds_light(radiance) : written(radiance)) && (reflected == nil || holds_light(reflected)),
                         .reason = "light gathers in a readable and writable RGBA texture, of 32-bit floats for traced light and 16 or 32 for any other"},
                     {.holds = identified && std::ranges::all_of(planes.subspan(first_guide, plane_count - first_guide - 1U), written) && std::ranges::all_of(planes, matches),
                         .reason = "the planes beside the light must be writable at its size, floating point but for the RG32Uint identities"}})
        .and_then([&] { return each(std::views::enumerate(shots), stated); });
}

// --- [RENDERING]

auto light_key(const Drawing& drawing, material_shot shot) -> std::uint64_t {
    shot.sampling.samples = shot.sampling.settled = shot.restarts = 0U;
    return digest_of(shot, handle(drawing.planes[1]), drawing.shapes->edit).value();
}

auto draw_shot(Drawing& drawing, Schedule& schedule, const material_shot& shot, std::size_t index, std::optional<material_scene::Drawn_shot> held, const Formed_picture& formed)
    -> std::expected<Drawn_part, Failure> {
    const auto& shapes = *drawing.shapes;
    const auto& library = *shapes.library;
    const auto& planes = drawing.planes;
    const auto& sampling = shot.sampling;
    const auto size = drawing.size;
    const auto light = light_key(drawing, shot);
    const auto beside = std::span{planes}.subspan(first_guide);
    const auto guides = std::ranges::fold_left(beside, Digest{}, [](Digest digest, id<MTLTexture> plane) static { return digest.add(handle(plane)); }).value();
    const auto openings = shapes.plane && !takes_rays(shot) ? nil : drawing.shaded_openings;
    const bool denoised = sampling.method == material_method_denoised;
    const bool surfaces = sampling.method == material_method_surfaces;
    auto known = shot.restarts == 0U ? std::move(held) : std::nullopt;
    const bool stands = known && known->light == light && known->lighting.lock() == drawing.lighting;
    const auto start = stands && !denoised && !drawing.moved ? known->samples : 0U;
    const auto view_at = [&](MTLSize extent) {
        return material_path_view{
            .environment = drawing.lighting->environment,
            .view = sized(shot.view, extent),
            .previous = sized(known ? known->view : shot.view, extent).camera,
            .corner = {.x = static_cast<std::uint32_t>(index * size.width), .y = 0U},
            .light_count = surfaces ? 0U : drawing.lamps.count,
            .centered = shot.centered,
            .frame = start,
            .bounces = sampling.bounces,
            .scatterings = sampling.scatterings,
            .seed = sampling.seed,
            .brightest = sampling.brightest,
            .white_luminance = sampling.white_luminance,
            .exterior_ior = sampling.exterior_ior,
            .seen = known ? known->edit : shapes.edit,
            .mask_count = static_cast<std::uint32_t>(drawing.lighting->masks.size()),
            .surfaces = surfaces ? 1U : 0U,
            .formed = formed.held,
            .masks = drawing.lamps.masks.gpuAddress
        };
    };
    const auto shaded = [&](const material_path_view& view, std::vector<id<MTLTexture> _Nullable> chosen) {
        chosen.resize(plane_count + seen_planes);
        chosen.append_range(std::array{formed.rows, formed.parts});
        return shade(drawing, schedule, view, openings, chosen);
    };
    const auto drawn = [&](std::uint32_t samples) {
        return material_scene::Drawn_shot{.view = shot.view, .lighting = drawing.lighting, .light = light, .guides = guides, .edit = shapes.edit, .samples = samples, .size = size, .formed = formed};
    };

    // --- [GUIDES]

    const auto guide = [&] -> std::expected<void, Failure> {
        auto view = view_at(size);
        view.centered = 1U;
        std::vector<id<MTLTexture> _Nullable> chosen(first_guide);
        chosen.append_range(beside);
        const bool stays = stands && known->guides == guides && (!denoised || known->rested > 0U);
        const bool wanted = !stays && std::ranges::any_of(beside, [](id<MTLTexture> plane) static { return plane != nil; });
        return wanted ? shaded(view, std::move(chosen)) : std::expected<void, Failure>{};
    };

    // --- [GATHERED]

    const auto added = [&] {
        const auto view = view_at(size);
        const auto sample = [&](std::uint32_t done) {
            auto next = view;
            next.frame += done;
            return shaded(next, {planes[0], planes[1]});
        };
        return (sampling.method == material_method_traced ? trace(drawing, schedule, view, sampling.samples, {planes[0], planes[1]}, drawing.progress)
                                                          : gathered(sampling.samples, drawing.progress, sample))
            .transform([&](std::uint32_t done) { return Drawn_part{.shown = drawn(std::saturating_add(start, done)), .whole = done == sampling.samples}; });
    };

    // --- [DENOISED]

    const auto cleaned = [&] {
        const auto device = library.device();
        const bool filtered = filters(device, shot.view);
        const auto rendered = reconstruction_render_size(
            device, {.width = static_cast<std::uint32_t>(size.width), .height = static_cast<std::uint32_t>(size.height)}, sampling.scale > 0.0F ? 1.0F / sampling.scale : 1.0F);
        const auto traced = MTLSizeMake(rendered.width, rendered.height, 1U);
        auto prior = known.and_then([](material_scene::Drawn_shot& before) static { return std::exchange(before.denoiser, std::nullopt); });
        const bool serves = prior && prior->filters == filtered;
        const bool fits = serves && same(prior->shown, size) && same(prior->traced, traced);
        const bool follows = fits || (serves && !same(known->size, size));
        const bool rests = fits && stands;
        const auto frames = known ? known->frames : 0U;
        const auto draw = [&](material_scene::Denoiser denoiser) {
            Moving_frame frame{
                .view = view_at(denoiser.traced),
                .samples = sampling.samples,
                .settled = sampling.settled != 0U ? sampling.settled : usual_settled,
                .follows = follows,
                .rested = rests ? std::optional{known->rested} : std::nullopt
            };
            frame.view.view.jitter = reconstruction_jitter(frames);
            frame.view.centered = 1U;
            frame.view.seed += frames;
            return denoise(drawing, schedule, frame, denoiser).transform([&] {
                const auto rested = frame.rested.transform([](std::uint32_t count) static { return std::saturating_add(count, 1U); }).value_or(0U);
                const auto share = static_cast<double>(denoiser.traced.width * denoiser.traced.height) / static_cast<double>(size.width * size.height);
                auto shown = drawn(static_cast<std::uint32_t>(std::fmin(static_cast<double>(rested) * sampling.samples * share, double{most_samples})));
                shown.frames = frames + 1U;
                shown.rested = rested;
                shown.denoiser = std::move(denoiser);
                return Drawn_part{.shown = std::move(shown), .whole = true};
            });
        };
        auto denoiser = std::move(prior).value_or(material_scene::Denoiser{});
        return (follows ? std::expected<material_scene::Denoiser, Failure>{std::move(denoiser)} : resized(library, std::move(denoiser), traced, size, filtered)).and_then(draw);
    };
    return guide().and_then([&] { return denoised ? cleaned() : added(); });
}

auto render(material_scene& scene,
    const std::shared_ptr<const Shapes>& shapes,
    const std::shared_ptr<const Lighting>& lighting,
    std::span<const material_shot> shots,
    const material_picture& picture,
    scheduling_pace pace,
    const Progress& progress) -> std::expected<void, Failure> {
    const auto& library = *scene.library;
    const auto planes = planes_of(picture);
    const id<MTLTexture> radiance = planes.front();
    const id<MTLTexture> follows = borrowed(picture.follows);
    const bool traced = takes(shots, material_method_traced);
    const bool guided = std::ranges::any_of(planes | std::views::drop(first_guide), [](id<MTLTexture> plane) static { return plane != nil; });
    const auto shades = [&](const material_shot& shot) { return (takes_rays(shot) || !shapes->plane) && (guided || shot.sampling.method != material_method_traced); };
    const auto lined = [&](const Kernel& kernel, bool needed) { return needed ? openings_of(library, *shapes->rays, kernel, progress) : std::expected<id<MTLBuffer>, Failure>{nil}; };
    const auto drawn = [&](Lamps lamps, id<MTLBuffer> _Nullable traced_openings, id<MTLBuffer> _Nullable shaded_openings) -> std::expected<void, Failure> {
        const auto stream = scene.picture(radiance, follows);
        const std::unique_lock turn{stream->turn};
        Drawing drawing{
            .shapes = shapes,
            .lighting = lighting,
            .lamps = std::move(lamps),
            .progress = progress,
            .size = MTLSizeMake(radiance.width / shots.size(), radiance.height, 1U),
            .planes = planes,
            .moved = follows != nil && follows != radiance,
            .traced_openings = traced_openings,
            .shaded_openings = shaded_openings,
            .paths = stream->paths,
            .reached = lighting->reached
        };
        drawing.reached.push_back(drawing.lamps.masks);
        std::ranges::for_each(shapes->plane, [&](const Tables& plane) { drawing.reached.append_range(plane.reached); });
        std::ranges::for_each(data::outcomes::borrowed(shapes->rays.get()), [&](const Rays& rays) { drawing.reached.append_range(rays.reached); });
        drawing.reached.append_range(std::array{filled(traced_openings), filled(shaded_openings)} | std::views::join);
        const auto formed_at = [&](const auto& entry) {
            const auto& [index, shot] = entry;
            const auto at = static_cast<std::size_t>(index);
            const auto former = at < stream->shots.size() ? stream->shots[at].formed : Formed_picture{};
            return shot.sampling.method == material_method_formed ? form_picture(scene, drawing, shot, former) : std::expected<Formed_picture, Failure>{};
        };
        const auto lit = [&](const std::vector<Formed_picture>& formed) {
            auto held = std::exchange(stream->shots, {});
            held.resize(held.size() == shots.size() ? held.size() : 0U);
            const auto step = [&](Schedule& schedule, const auto& entry) {
                const auto& [index, shot] = entry;
                const auto at = static_cast<std::size_t>(index);
                auto before = at < held.size() ? std::optional{std::move(held[at])} : std::nullopt;
                const auto left = [&] { return Drawn_part{.shown = std::move(before).value_or(material_scene::Drawn_shot{}), .whole = false}; };
                return stopped(data::outcomes::borrowed(progress.cancelled)) ? std::expected<Drawn_part, Failure>{left()} : draw_shot(drawing, schedule, shot, at, std::move(before), formed[at]);
            };
            return library.queue->submit([&](Schedule& schedule) { return traverse(std::views::enumerate(shots), [&](const auto& entry) { return step(schedule, entry); }); },
                {.pace = pace.command > 0.0F || traced ? pace : scheduling_pace_frame});
        };
        const auto kept = [&](std::vector<Drawn_part> parts) -> std::expected<void, Failure> {
            stream->paths = drawing.paths;
            stream->shots = parts | std::views::transform([](Drawn_part& part) static { return std::move(part.shown); }) | std::ranges::to<std::vector>();
            return std::ranges::all_of(parts, &Drawn_part::whole) ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller stopped the picture");
        };
        return valid({{.holds = independent(planes, drawing.reached), .reason = "the planes of the picture overlap one another or an input of the scene"}})
            .and_then([&] { return traverse(std::views::enumerate(shots), formed_at); })
            .and_then(lit)
            .and_then(kept);
    };
    return lamps_of(*lighting, shapes->bounds, library.queue->memory()).and_then([&](Lamps lamps) {
        return lined(traced_kernel(), traced || takes(shots, material_method_denoised)).and_then([&](id<MTLBuffer> _Nullable traced_openings) {
            return lined(shaded_kernel(), std::ranges::any_of(shots, shades)).and_then([&](id<MTLBuffer> _Nullable shaded_openings) {
                return drawn(std::move(lamps), traced_openings, shaded_openings);
            });
        });
    });
}

}

// --- [LIFETIME]

auto material_lighting::edit(const material_light_rig& rig) -> std::expected<void, Failure> {
    const std::unique_lock changing{editing};
    return make_lighting(*library, rig, standing()).transform([&](std::shared_ptr<const Lighting> made) {
        const std::unique_lock held{turn};
        lit = std::move(made);
    });
}

// --- [LIGHTING_INTERFACE]

auto material_lighting_create(
    material_library* library, const material_light_rig* _Nullable rig, material_lighting* _Nullable* _Nonnull lighting, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        return graphics::materials::on_device(*library).and_then([&](const Library& opened) {
            auto made = std::make_unique<material_lighting>(opened.shared_from_this());
            return made->edit(rig != nullptr ? *rig : usual_rig(opened)).transform([&] { *lighting = made.release(); });
        });
    }));
}

auto material_lighting_edit(material_lighting* lighting, const material_light_rig* _Nullable rig, const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] { return lighting->edit(rig != nullptr ? *rig : usual_rig(*lighting->library)); }));
}

auto material_lighting_rig_read(const material_lighting* lighting) noexcept -> material_light_rig { return lighting->standing()->rig; }

auto material_lighting_environment_read(const material_lighting* lighting, void* _Nullable* _Nullable radiance, void* _Nullable* _Nullable filtered, metal_light* _Nullable sun) noexcept
    -> metal_environment {
    const auto lit = lighting->standing();
    std::ranges::for_each(data::outcomes::borrowed(radiance), [&](void* _Nullable& into) { into = (__bridge void*)lit->maps.radiance; });
    std::ranges::for_each(data::outcomes::borrowed(filtered), [&](void* _Nullable& into) { into = (__bridge void*)lit->maps.filtered; });
    std::ranges::for_each(data::outcomes::borrowed(sun),
        [&](metal_light& into) { into = lit->maps.sun.transform([&](const Panorama_sun& found) { return sun_lamp(found, lit->rig); }).value_or(metal_light{.shape = metal_light_shape_distant}); });
    return lit->environment;
}

auto material_lighting_destroy(material_lighting* _Nullable lighting) noexcept -> void { const std::unique_ptr<material_lighting> ended{lighting}; }

// --- [SCENE]

auto material_scene_supported(const material_library* library) noexcept -> bool {
    return graphics::materials::on_device(*library).transform([](const Library& opened) static { return traces_rays(opened.device()); }).value_or(false);
}

auto material_scene_create(material_library* library,
    const material_shape* shapes,
    size_t count,
    const uint32_t* _Nullable cancelled,
    material_scene* _Nullable* _Nonnull scene,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        std::vector<Held_bake> bakes{};
        return graphics::materials::on_device(*library)
            .and_then([&](const Library& opened) { return formed_shapes(opened, data::outcomes::borrowed(shapes, count), nullptr, bakes, {.cancelled = cancelled}); })
            .transform([&](std::shared_ptr<const Shapes> formed) { *scene = std::make_unique<material_scene>(library->state, std::move(formed)).release(); });
    }));
}

auto material_scene_edit(material_scene* scene, const material_shape* shapes, size_t count, const uint32_t* _Nullable cancelled, const material_error* _Nullable* _Nullable error) noexcept
    -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] {
        const std::unique_lock editing{scene->editing};
        return formed_shapes(*scene->library, data::outcomes::borrowed(shapes, count), scene->standing(), scene->bakes, {.cancelled = cancelled}).transform([&](std::shared_ptr<const Shapes> formed) {
            const std::unique_lock turn{scene->turn};
            scene->shapes = std::move(formed);
        });
    }));
}

auto material_scene_bounds_read(const material_scene* scene) noexcept -> material_bounds { return scene->standing()->bounds; }

auto material_scene_shot_read(const material_scene* scene, material_view view, float aspect) noexcept -> material_shot {
    return {.view = framed(scene->standing()->bounds, view, aspect), .sampling = material_sampling_quick};
}

auto material_scene_render(material_scene* scene,
    const material_lighting* _Nullable lighting,
    const material_shot* shots,
    size_t count,
    const material_picture* picture,
    scheduling_pace pace,
    const uint32_t* _Nullable cancelled,
    const material_error* _Nullable* _Nullable error) noexcept -> material_status {
    return answered(data::outcomes::borrowed(error), contain([&] -> std::expected<void, Failure> {
        const auto& library = *scene->library;
        const auto stated = data::outcomes::borrowed(shots, count);
        const auto usual = [&] { return scene->usual.edit(usual_rig(library)).transform([&] { return scene->usual.standing(); }); };
        const auto lit = [&] -> std::expected<std::shared_ptr<const Lighting>, Failure> {
            return lighting == nullptr                               ? usual()
                   : lighting->library.get() != scene->library.get() ? failure(Cause::invalid, "the lighting belongs to another material library")
                                                                     : std::expected<std::shared_ptr<const Lighting>, Failure>{lighting->standing()};
        };
        const auto formed = [&] -> std::expected<std::shared_ptr<const Shapes>, Failure> {
            const std::unique_lock editing{scene->editing};
            const auto latest = scene->standing();
            const std::array plane{material_shape{.form = material_form_plane}};
            return latest->rays ? std::expected<std::shared_ptr<const Shapes>, Failure>{latest} : with_rays(*latest, plane).transform([&](const std::shared_ptr<const Shapes>& built) {
                const std::unique_lock turn{scene->turn};
                return scene->shapes = built;
            });
        };
        const auto standing = [&] {
            const auto shapes = scene->standing();
            return shapes->rays || std::ranges::none_of(stated, takes_rays) ? std::expected<std::shared_ptr<const Shapes>, Failure>{shapes} : formed();
        };
        return accepted(library, stated, planes_of(*picture)).and_then(lit).and_then([&](const std::shared_ptr<const Lighting>& used) {
            return standing().and_then([&](const std::shared_ptr<const Shapes>& shapes) { return render(*scene, shapes, used, stated, *picture, pace, {.cancelled = cancelled}); });
        });
    }));
}

auto material_scene_samples_read(const material_scene* scene, void* radiance) noexcept -> std::uint32_t {
    const auto found = scene->drawn_into((__bridge id<MTLTexture>)radiance);
    const auto counted = [&] {
        const std::unique_lock turn{found->turn};
        return found->shots.empty() ? 0U : std::ranges::min(found->shots | std::views::transform(&material_scene::Drawn_shot::samples));
    };
    return found ? counted() : 0U;
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { const std::unique_ptr<material_scene> ended{scene}; }

#pragma clang assume_nonnull end
