#include "scene.h"

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <objc/objc.h>
#include <simd/simd.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cmath>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <limits>
#include <map>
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
#include <tuple>
#include <type_traits>
#include <utility>
#include <vector>

#include "bake.hxx"
#include "catalog.hxx"
#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/traversal.hxx"
#include "graphics/imaging/camera/lens.h"
#include "graphics/materials/baking/domain.hxx"
#include "graphics/materials/baking/steps.hxx"
#include "graphics/materials/layouts/drawn.h"
#include "graphics/materials/layouts/unit_list.h"
#include "graphics/reconstruction/frames.h"
#include "graphics/reconstruction/history.h"
#include "graphics/scheduling/plan.hxx"
#include "graphics/scheduling/queue.hxx"
#include "graphics/scheduling/transients.hxx"
#include "graphics/shading/color/spaces.h"
#include "graphics/shading/light/rigs.h"
#include "graphics/shading/presets.h"
#include "graphics/shading/vectors.hxx"
#include "graphics/vector/outlines.h"
#include "library.hxx"
#include "records.hxx"
#include "sampler.hxx"
#include "scene.hxx"

#pragma clang assume_nonnull begin

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;
using graphics::materials::answer;
using graphics::materials::Bake;
using graphics::materials::Environment;
using graphics::materials::full_levels;
using graphics::materials::handle_of;
using graphics::materials::independent;
using graphics::materials::Instanced;
using graphics::materials::levels_of;
using graphics::materials::Library;
using graphics::materials::Program;
using graphics::materials::Progress;
using graphics::materials::Sampled_surface;
using graphics::scheduling::Access;
using graphics::scheduling::Bound;
using graphics::scheduling::buffer;
using graphics::scheduling::bytes;
using graphics::scheduling::Cause;
using graphics::scheduling::Command;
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
using graphics::scheduling::Rule;
using graphics::scheduling::Schedule;
using graphics::scheduling::Shape;
using graphics::scheduling::stopped;
using graphics::scheduling::Storing;
using graphics::scheduling::Stream;
using graphics::scheduling::texture;
using graphics::scheduling::Transient;
using graphics::scheduling::Transients;
using graphics::scheduling::valid;
using graphics::shading::packed;
using graphics::shading::unpacked;

namespace {

// --- [VALUES] --------------------------------------------------------------------------

constexpr auto sheet_rows = material_stored_rows(material_property_sheet_ior, material_property_sheet_height, material_property_sheet_color, material_property_reverse_color);
constexpr auto wanted_rows = material_surface_rows
                             | material_stored_rows(material_property_glint_density, material_property_coarse_glint_density, material_property_slope_covariance, material_property_sky)
                             | material_wall_rows
                             | sheet_rows;
constexpr auto coat_row = material_row(material_property_coat_height);
constexpr auto usual_texels = 1024U;
constexpr auto most_usual_cells = 1024U;
constexpr auto smooth_cells = 384U;
constexpr auto raised_cells = 256U;
constexpr auto usual_rounding = 0.1F;
constexpr auto whole_share = 0.5F;
constexpr auto held_share = 0.25F;
constexpr auto margin_share = 0x1p-4F;
constexpr auto bare_margin = 0x1p-14F;
constexpr auto same_facing = 0.9999F;
constexpr auto miter_sweeps = 16U;
constexpr auto miter_error = 0.05F;
constexpr auto longest_miter = 3.0F;
constexpr auto strand_controls = 4UZ;
constexpr auto triangle_corners = 3UZ;
constexpr auto listed_columns = 6UZ;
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
constexpr auto plane_count = offsetof(material_picture, follows) / sizeof(id<MTLTexture>);
constexpr auto depth_plane = std::size_t{material_plane_guides} + material_guide_depths;
constexpr auto rays_at_surface = 3U;
constexpr auto most_samples = 65536U;
constexpr auto depth_span = 100.0F;
constexpr auto least_radius = 1.0e-6F;
constexpr auto most_cuts = 0xFU;
constexpr auto most_materials = 0xFFFFFFFU;
constexpr auto least_distance = 1.01F;
static_assert(plane_count == material_plane_places && offsetof(material_picture, normals) == material_plane_guides * sizeof(id<MTLTexture>)
              && offsetof(material_picture, depths) == depth_plane * sizeof(id<MTLTexture>) && offsetof(material_picture, identities) == material_plane_identities * sizeof(id<MTLTexture>));
constexpr material_bounds nowhere{
    .least = {.x = std::numeric_limits<float>::infinity(), .y = std::numeric_limits<float>::infinity(), .z = std::numeric_limits<float>::infinity()},
    .most = {.x = -std::numeric_limits<float>::infinity(), .y = -std::numeric_limits<float>::infinity(), .z = -std::numeric_limits<float>::infinity()}
};

// --- [TYPES] ---------------------------------------------------------------------------

// --- [COMPARISON]

template <typename Value>
concept Plain = std::is_arithmetic_v<Value> || std::is_enum_v<Value> || std::same_as<Value, packed_float4x4> || requires(const Value& value) { value.xy; };

class MEANING("What two states are compared by, field after field, with the textures among it kept alive so none can take the address of another") Value_key {
public:
    auto add(const auto&... held) [[clang::lifetimebound]] -> Value_key& {
        (..., put(held));
        return *this;
    }

    auto digest() const -> std::uint64_t { return Digest{}.add(values_).value(); }

    auto operator==(const Value_key& other) const -> bool { return values_ == other.values_; }

private:
    template <Plain Value>
    auto put(const Value& value) -> void {
        values_.append_range(std::as_bytes(std::span{&value, 1UZ}));
    }

    auto put(id<MTLTexture> _Nullable image) -> void {
        textures_.append_range(filled(image));
        put(std::bit_cast<std::uintptr_t>((__bridge const void*)image));
    }

    template <std::ranges::sized_range Values>
    auto put(const Values& values) -> void {
        put(std::size_t{std::ranges::size(values)});
        std::ranges::for_each(values, [this](const auto& value) { this->put(value); });
    }

    template <typename Record>
        requires(std::is_class_v<Record> && std::is_aggregate_v<Record> && !Plain<Record> && !std::ranges::range<Record>)
    auto put(const Record& record) -> void {
        const auto& [... fields] = record;
        (..., put(fields));
    }

    std::vector<std::byte> values_{};
    std::vector<id<MTLTexture>> textures_{};
};

struct Surface_key {
    Value_key formed MEANING("Program with its instance and depth, or the rows given in its place"){};
    Value_key domain{};
    Value_key around{};
    bool raises MEANING("Its surroundings decide where the relief starts"){};

    auto digest() const -> std::uint64_t { return Digest{}.add(formed.digest()).add(domain.digest()).add(around.digest()).value(); }

    auto operator==(const Surface_key&) const -> bool = default;

    MEANING("Whether what formed the earlier surface can go on with this one") auto continues(const Surface_key& earlier) const -> bool {
        return domain == earlier.domain && raises == earlier.raises && (!raises || around == earlier.around);
    }
};

struct Form_key {
    Value_key topology MEANING("Decides every vertex. The lists of a body without a revision are compared beside it"){};
    Value_key relief MEANING("Heights a structure can be refitted to"){};

    auto operator==(const Form_key&) const -> bool = default;
};

// --- [LIGHTING]

struct Panorama_sun {
    simd_float3 toward;
    simd_float3 irradiance;
    simd_float3 clear;
    float radius;
    material_sky_patch patch;
};

struct Panorama {
    id<MTLTexture> _Nullable image{};
    std::optional<Panorama_sun> sun{};
};

struct Surrounding_maps {
    Value_key key;
    id<MTLTexture> _Nullable panorama;
    id<MTLTexture> radiance;
    id<MTLTexture> filtered;
    std::optional<Panorama_sun> sun{};
};

struct Placed_rig {
    explicit Placed_rig(const shading_light_rig& rig)
        : lights_(rig.lamps.count + shading_light_rig_added_lamps),
          emitters_(lights_.size()),
          cards_(rig.cards.count),
          placed_{shading_rig_place(&rig, &shading_light_daylight_measured, standing, lights_.data(), emitters_.data(), cards_.data())} {}

    auto sources() const [[clang::lifetimebound]] -> material_light_sources {
        return {
            .lights = {.first = lights_.data(), .count = placed_.lamps},
            .masks = {.first = cards_.data(), .count = placed_.cards},
            .emitters = {.first = emitters_.data(), .count = placed_.lamps},
            .backdrop = placed_.surroundings,
            .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}
        };
    }

private:
    static constexpr packed_float4x4 standing{.rows = {{0.5F, 0.0F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.5F, 0.0F}, {0.0F, -0.5F, 0.0F, 0.0F}, {0.0F, 0.0F, 0.0F, 1.0F}}};

    std::vector<shading_light> lights_;
    std::vector<shading_lamp> emitters_;
    std::vector<shading_light_mask> cards_;
    shading_light_rig_placed placed_;
};

struct Lighting {
    Surrounding_maps maps;
    std::optional<Surrounding_maps> reflection;
    std::optional<Surrounding_maps> background;
    Value_key key;
    std::vector<shading_light> lights;
    std::optional<shading_light> sun;
    std::vector<shading_light_mask> masks;
    std::vector<shading_lamp> emitters;
    std::vector<shading_lamp_source> sources;
    std::vector<id<MTLAllocation>> reached;
    std::map<id<MTLTexture>, id<MTLTexture>> leveled{};
    shading_light_environment environment;
    shading_light_environment mirrored;
    shading_light_environment distant;
    material_light_sources rig;
};

// --- [SURFACES]

struct Surface_rows {
    std::shared_ptr<const Surface_key> key{};
    std::shared_ptr<const Program> program{};
    std::shared_ptr<const Program> outlined{};
    std::vector<id<MTLTexture>> inputs{};
    material_texel texel;
    std::uint64_t row_mask;
    id<MTLTexture> _Nullable rows;
    packed_float2 extent;
    std::optional<Sampled_surface> source{};
    id<MTLTexture> _Nullable ranges{};
    packed_float2 heights{};
    float margin{};
    float depth = 1.0F;

    auto forms() const -> bool { return source && (source->spatial || rows != nil); }

    auto effective() const [[clang::lifetimebound]] -> const std::shared_ptr<const Program>& { return source ? source->program : outlined; }

    auto is_raised() const -> bool { return ranges != nil; }

    auto varies(material_property property) const -> bool { return (row_mask >> material_row(property) & 1U) != 0U; }

    auto scatters() const -> bool;
    auto is_pane(bool sheet) const -> bool;
    auto is_opaque(bool sheet) const -> bool;
};

struct Bake_place {
    std::uint32_t object;
    std::size_t ordinal;
    std::size_t slot;

    auto operator==(const Bake_place&) const -> bool = default;
};

struct Held_bake {
    Bake_place place{};
    std::shared_ptr<const Surface_key> key{};
    std::unique_ptr<material_bake> bake;
};

struct Formed_picture {
    std::weak_ptr<const std::vector<packed_float3>> corners MEANING("Owner of the places its rays met"){};
    Value_key seen{};
    std::uint64_t contents MEANING("Number its points went by, 0 where nobody can ask for them again"){};
    std::uint32_t edit{};
    std::uint64_t held{};
    id<MTLTexture> _Nullable rows{};
    id<MTLTexture> _Nullable parts{};
};

// --- [FORMS]

struct Section {
    std::size_t surface{};
    std::size_t triangles{};
    std::uint64_t vertices{};
    std::uint64_t strands{};
    std::uint64_t indices{};
    std::uint64_t objects{};
    std::uint64_t rims{};
};

struct MEANING("Triangles of a mesh, those of one slot after another") Body_columns {
    std::vector<std::uint32_t> order{};
    std::vector<std::uint32_t> parts MEANING("Part of each, empty where the mesh names none"){};
    std::vector<Section> sections MEANING("Slots that hold any, with their count"){};
};

struct Form {
    Form_key key{};
    std::vector<Section> sections{};
    std::vector<id<MTLAllocation>> reached{};
    id<MTLBuffer> _Nullable vertices{};
    id<MTLTexture> _Nullable positions{};
    std::array<id<MTLBuffer> _Nullable, listed_columns> columns MEANING("Lists of a body without a revision, as lists_of orders them"){};
    id<MTLAccelerationStructure> structure{};
    material_bounds bounds{nowhere};
};

struct Placed_shape {
    std::vector<std::shared_ptr<const Surface_rows>> surfaces;
    std::vector<std::uint32_t> materials;
    Form_key key{};
    material_grid grid;
    shading_surface_fiber fiber;
    material_shape_instance instance;

    auto is_raised() const -> bool {
        return grid.form != material_form_strands && std::ranges::any_of(surfaces, [](const auto& surface) static { return surface->is_raised(); });
    }

    auto heights() const -> packed_float2 {
        return is_raised() ? std::ranges::fold_left(surfaces,
                                 packed_float2{},
                                 [](packed_float2 held, const auto& surface) static { return packed_float2{std::min(held.x, surface->heights.x), std::max(held.y, surface->heights.y)}; })
                           : packed_float2{};
    }
};

struct Tables {
    id<MTLBuffer> record{};
    std::vector<std::shared_ptr<const Form>> forms{};
    std::vector<id<MTLAllocation>> reached{};
    std::set<id<MTLTexture>> inputs{};
    Value_key hits MEANING("Decides where a ray meets the shapes, with the addresses of forms and surfaces these tables keep"){};
    std::shared_ptr<const std::vector<packed_float3>> corners MEANING("Passed on while rays meet the shapes in the same places"){};
    std::map<std::shared_ptr<const Surface_rows>, std::vector<material_sampled_object>> samples{};
    std::uint64_t mask{};
    bool spatial{};
};

struct Rays {
    id<MTLAccelerationStructure> instances{};
    Tables tables{};
    std::vector<id<MTLAllocation>> reached{};
};

struct Shapes {
    std::shared_ptr<const Library> library;
    bool scatters;
    std::vector<Placed_shape> placed;
    std::uint32_t edit;
    std::vector<std::shared_ptr<const Form>> earlier MEANING("Forms with a structure the next rays can take, each once");
    std::optional<Tables> plane{};
    material_bounds bounds{nowhere};
    std::shared_ptr<const Rays> rays{};

    auto tables() const [[clang::lifetimebound]] -> const Tables& { return plane ? *plane : rays->tables; }
};

struct Pending_form {
    Form form;
    MTL4PrimitiveAccelerationStructureDescriptor* descriptor{};
    std::vector<Pass> passes{};
    std::vector<id<MTLAllocation>> supplied{};
    std::shared_ptr<const Form> source{};
    packed_float2 heights{};
};

struct Body_corner {
    simd_float3 point;
    simd_float3 outward;
    bool raised;
};

struct Body_side {
    std::array<simd_float3, 4> corners;
    simd_float3 outward;
    material_rim_flags flags{material_rim_flags_plain};
};

struct Affine {
    simd_float3x3 axes;
    simd_float3 origin;
};

}

struct material_lighting {
    explicit material_lighting(std::shared_ptr<const Library> opened)
        : library_{std::move(opened)} {}

    auto standing() const -> std::shared_ptr<const Lighting> {
        const std::unique_lock held{turn_};
        return lit_;
    }

    auto edit(std::optional<const material_light_sources&> rig = std::nullopt) -> std::expected<void, Failure>;

    auto owner() const [[clang::lifetimebound]] -> const Library& { return *library_; }

private:
    std::shared_ptr<const Library> library_;
    std::shared_ptr<const Lighting> lit_{};
    std::mutex editing_{};
    mutable std::mutex turn_{};
};

struct material_scene {
    struct Denoiser {
        std::shared_ptr<reconstruction_scaler> scaler{};
        Stream frames{};
        std::array<id<MTLTexture>, reconstruction_history_role_picture + 1U> planes{};
        id<MTLTexture> moving{};
        MTLSize traced{};
        MTLSize shown{};
        bool filters{};
    };

    struct Seen_plane {
        __weak id<MTLTexture> _Nullable texture;
        bool given;

        static auto of(id<MTLTexture> _Nullable plane) -> Seen_plane { return {.texture = plane, .given = plane != nil}; }

        auto shows(id<MTLTexture> _Nullable plane) const -> bool {
            const id<MTLTexture> _Nullable held = texture;
            return given == (plane != nil) && held == plane;
        }
    };

    struct Drawn_shot {
        shading_camera_view view{};
        std::weak_ptr<const Lighting> lighting{};
        Value_key asked MEANING("All of the shot that decides its light"){};
        Seen_plane reflected{};
        std::vector<Seen_plane> guides{};
        std::uint32_t edit{};
        std::uint32_t samples{};
        std::uint32_t frames MEANING("Frames of the moving view, which its jitter and seed count"){};
        std::uint32_t rested MEANING("Frames gathered since the view came to rest"){};
        std::uint64_t traced MEANING("Paths those frames gathered over all pixels"){};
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

    struct Reserved_pictures {
        std::shared_ptr<Picture> source;
        std::shared_ptr<Picture> target;
        std::shared_ptr<const void> held MEANING("Lock on both while anyone holds it");
    };

    auto picture_of(id<MTLTexture> texture) const [[clang::lifetimebound]] {
        return data::outcomes::find(pictures, [&](const auto& picture) { return picture->destination == texture; });
    }

    auto drawn_into(id<MTLTexture> texture) const -> std::shared_ptr<Picture> {
        const std::unique_lock held{turn};
        return picture_of(texture).value_or(nullptr);
    }

    MEANING("History of the texture a view was drawn into and of the one it goes to, held until both locks end") auto reserved(id<MTLTexture> before, id<MTLTexture> output) -> Reserved_pictures {
        const auto entry = [&](id<MTLTexture> texture) {
            const auto known = picture_of(texture);
            return known ? *known : pictures.emplace_back(std::make_shared<Picture>(texture));
        };
        const auto entered = [&] {
            const std::unique_lock held{turn};
            std::erase_if(pictures, [](const auto& picture) static { return picture->destination == nil; });
            const auto source = entry(before);
            return std::pair{source, entry(output)};
        };
        const auto attempted = [&] -> std::optional<Reserved_pictures> {
            const auto [source, target] = entered();
            const auto locked = source == target ? std::shared_ptr<const void>{std::make_shared<std::scoped_lock<std::mutex>>(source->turn)}
                                                 : std::shared_ptr<const void>{std::make_shared<std::scoped_lock<std::mutex, std::mutex>>(source->turn, target->turn)};
            const bool stands = drawn_into(before) == source && drawn_into(output) == target;
            return stands ? std::optional{Reserved_pictures{.source = source, .target = target, .held = locked}} : std::nullopt;
        };
        auto found = attempted();
        return found ? *std::move(found) : reserved(before, output);
    }

    MEANING("Leaves the history of a view with the texture it went to") auto settle(const Reserved_pictures& held, std::vector<Drawn_shot> shots) -> void {
        held.target->shots = std::move(shots);
        const std::unique_lock changing{turn};
        std::erase_if(pictures, [&](const auto& picture) { return picture == held.source && picture != held.target; });
    }

    MEANING("Number of points nobody gathered before, 0 once all are given") auto numbered() -> std::uint64_t {
        points = std::saturating_add(points, std::uint64_t{1U});
        return points != std::numeric_limits<std::uint64_t>::max() ? points : 0U;
    }

    std::shared_ptr<const Library> library;
    std::shared_ptr<const Shapes> shapes;
    std::vector<std::shared_ptr<Picture>> pictures{};
    std::vector<Held_bake> bakes{};
    std::map<std::shared_ptr<const Surface_rows>, std::unique_ptr<material_sampler, std::constant_wrapper<material_sampler_destroy>>> samplers{};
    material_lighting usual{library};
    std::uint64_t points{};
    std::mutex editing{};
    std::mutex forming{};
    mutable std::mutex turn{};
};

namespace {

struct Frame_plane {
    reconstruction_history_role role;
    MTLPixelFormat format;
};

struct Lamps {
    id<MTLBuffer> records;
    std::uint32_t count;
    id<MTLBuffer> _Nullable masks;

    static auto length(std::size_t lights, std::size_t sources) -> std::size_t { return std::max(lights, 1UZ) * sizeof(shading_light) + sources * sizeof(shading_lamp_source); }
};

struct Drawing {
    std::shared_ptr<const Shapes> shapes;
    std::shared_ptr<const Lighting> lighting;
    Lamps lamps;
    Progress progress;
    MTLSize size;
    std::span<const id<MTLTexture> _Nullable, plane_count> planes;
    std::optional<Pass> traced;
    std::optional<Pass> shaded;
    id<MTLBuffer> _Nullable paths;

    auto guides() const { return planes.subspan(material_plane_guides); }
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

constexpr std::array frame_planes{
    Frame_plane{.role = reconstruction_history_role_light, .format = MTLPixelFormatRGBA32Float},
    Frame_plane{.role = reconstruction_history_role_normal, .format = MTLPixelFormatRGBA16Float},
    Frame_plane{.role = reconstruction_history_role_diffuse_albedo, .format = MTLPixelFormatRGBA16Float},
    Frame_plane{.role = reconstruction_history_role_specular_albedo, .format = MTLPixelFormatRGBA16Float},
    Frame_plane{.role = reconstruction_history_role_depth, .format = MTLPixelFormatR32Float},
    Frame_plane{.role = reconstruction_history_role_motion, .format = MTLPixelFormatRGBA16Float},
    Frame_plane{.role = reconstruction_history_role_roughness, .format = MTLPixelFormatR16Float},
    Frame_plane{.role = reconstruction_history_role_reflections, .format = MTLPixelFormatR16Float},
    Frame_plane{.role = reconstruction_history_role_changes, .format = MTLPixelFormatR16Float},
    Frame_plane{.role = reconstruction_history_role_reflected, .format = MTLPixelFormatRGBA16Float},
    Frame_plane{.role = reconstruction_history_role_picture, .format = MTLPixelFormatRGBA16Float}
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [RECORDS]

auto whole(float length) -> std::uint32_t { return static_cast<std::uint32_t>(std::max(std::rint(length), 1.0F)); }

auto square(std::size_t side) -> MTLSize { return MTLSizeMake(side, side, 1U); }

template <typename... Fact>
    requires(... && std::is_trivially_copyable_v<Fact>)
auto digest_of(const Fact&... fact) -> Digest {
    Digest held{};
    (..., held.add(std::as_bytes(std::span{&fact, 1UZ})));
    return held;
}

auto address_of(const auto& owner) -> std::uintptr_t { return std::bit_cast<std::uintptr_t>(owner.get()); }

auto placed_at(std::string place) {
    return [at = std::move(place)](Failure cause) {
        cause.message = std::format("{}: {}", at, cause.message);
        cause.place = cause.place.empty() ? at : graphics::materials::joined(at, cause.place);
        return cause;
    };
}

auto by_form(material_form form, std::invocable auto grid, std::invocable auto mesh, std::invocable auto strands) {
    switch (form) {
    case material_form_plane:
    case material_form_sphere:
    case material_form_cube:
    case material_form_positions:
        return grid();
    case material_form_mesh:
        return mesh();
    case material_form_strands:
        return strands();
    }
    __builtin_verbose_trap("graphics::materials", "a shape names a form outside its enumeration");
}

constexpr data::outcomes::Overloaded is_finite{
    [](packed_float2 at) static -> bool { return std::isfinite(at.x) && std::isfinite(at.y); },
    [](packed_float3 at) static -> bool { return simd_all(simd_abs(unpacked(at)) < std::numeric_limits<float>::infinity()); }
};

auto positive(packed_float2 size) -> bool { return size.x > 0.0F && size.y > 0.0F && is_finite(size); }

auto unset(packed_float2 size) -> bool { return size.x == 0.0F && size.y == 0.0F; }

// --- [SURFACES]

auto mapping_of(const material_shape& shape, std::span<const material_surface> surfaces) {
    const auto tiled = [&] {
        const auto& mesh = *shape.mesh;
        const auto inside = [](packed_float2 at) static { return at.x >= 0.0F && at.x <= 1.0F && at.y >= 0.0F && at.y <= 1.0F; };
        return mesh.coordinates == nullptr || !std::ranges::all_of(borrowed(mesh.coordinates, triangle_corners * mesh.triangle_count), inside);
    };
    const bool mesh = shape.form == material_form_mesh && std::ranges::any_of(surfaces, [](const material_surface& surface) static { return surface.program != nullptr; }) && tiled();
    return [&shape, mesh](const material_surface& surface) {
        const auto side = surface.program != nullptr ? surface.program->state->width() : 1.0F;
        const auto extent = !unset(surface.extent) ? surface.extent : !unset(shape.size) ? shape.size : packed_float2{side, side};
        const auto covers = [](float origin, float size, float length) static { return origin >= 0.0F && origin + size <= length * (1.0F + 0x1p-10F); };
        const auto size = unset(shape.size) ? extent : shape.size;
        const auto repeats = shape.form == material_form_mesh ? mesh : shape.form != material_form_strands && !(covers(shape.origin.x, size.x, extent.x) && covers(shape.origin.y, size.y, extent.y));
        return std::pair{extent, surface.program != nullptr && repeats};
    };
}

auto surroundings_of(const material_shape& shape, std::optional<const material_environment&> around, std::size_t slot) -> Value_key {
    const auto drawn = [](Value_key& key, const material_drawing& drawing) static {
        const auto& paths = *drawing.paths;
        const auto units = borrowed(drawing.units, paths.path_count);
        key.add(drawing.rule,
            drawing.flatness,
            borrowed(paths.paths, paths.path_count) | std::views::transform(&vector_path::verb_count),
            borrowed(paths.verbs, paths.verb_count),
            borrowed(paths.points, paths.point_count),
            borrowed(paths.weights, paths.weight_count),
            units.size());
        std::ranges::for_each(units, [&](const material_set_unit& unit) {
            const bool sized = unit.size.x > 0.0F && unit.size.y > 0.0F;
            key.add(unit.element, unit.kind, unit.lot, unit.standing, unit.address, unit.projection, unit.depth);
            key.add(sized ? std::array{unit.middle, unit.along, unit.size} : std::array<packed_float2, 3U>{});
        });
    };
    const auto stated = [&](const material_environment& held) {
        const auto& passes = held.passes;
        const auto supplies = borrowed(held.supplies, held.supply_count);
        Value_key key{};
        key.add(passes.finest, borrowed(passes.cycles), borrowed(passes.exposure), borrowed(passes.weathering), borrowed(passes.wash), borrowed(passes.grouping), supplies.size());
        std::ranges::for_each(supplies, [&](const material_supply& supply) {
            key.add(id<MTLTexture>{supply.texture}, supply.lane_count, graphics::materials::lanes_of(supply.lanes, supply.lane_count, 1U), supply.radius, supply.basis);
        });
        std::ranges::for_each(borrowed(passes.outline), [&](const material_outline& outline) {
            key.add(id<MTLTexture>{outline.mask}, outline.channel, outline.level, outline.diagonal, outline.capacity, outline.stock);
            std::ranges::for_each(borrowed(outline.drawing), [&](const material_drawing& drawing) { drawn(key, drawing); });
        });
        return key;
    };
    const auto named = [&](const material_environment& held) { return shape.contents != 0U ? Value_key{Value_key{}.add(shape.contents, slot)} : stated(held); };
    return around.transform(named).value_or(Value_key{});
}

auto relief_depth(const material_surface& surface) -> float { return std::max(0.0F, borrowed(surface.depth).value_or(1.0F)); }

// --- [BAKES]

auto domain_of(const material_program& program, const material_surface& surface, packed_float2 extent, bool repeats) -> material_domain {
    const auto texels = surface.texels != 0U ? surface.texels : usual_texels;
    const auto longest = static_cast<double>(std::max(extent.x, extent.y));
    const auto count = [&](float side) { return std::max(1U, static_cast<std::uint32_t>(std::rint(static_cast<double>(side) / longest * texels))); };
    auto domain = material_program_domain_read(&program, extent.x, count(extent.x), count(extent.y));
    domain.placement.origin = {.x = surface.corner.x, .y = surface.corner.y, .z = 0.0F};
    const auto alone = [&] {
        domain.across = domain.down = shading_texture_wrap_clamp;
        domain.overlap = domain.feather = domain.stretch = 0.0F;
        return domain;
    };
    return repeats ? domain : alone();
}

auto finest_of(material_domain domain) -> material_domain {
    constexpr auto finest = 1.0e-4F;
    constexpr auto longest = 1U << std::uint32_t{std::numeric_limits<float>::digits};
    const auto most = std::bit_floor(longest / std::max(domain.width, domain.height));
    const auto finer = std::min(most, std::bit_ceil(static_cast<std::uint32_t>(std::clamp(domain.placement.texel / finest, 1.0F, static_cast<float>(most)))));
    domain.width *= finer;
    domain.height *= finer;
    domain.placement.texel /= static_cast<float>(finer);
    return domain;
}

auto with_bake(Instanced instance,
    const material_domain& domain,
    const Environment& environment,
    const std::optional<Bake_place>& place,
    const std::shared_ptr<const Surface_key>& key,
    std::vector<Held_bake>& bakes,
    const auto& render) {
    const auto owner = graphics::materials::owner_of(instance.stated);
    const auto found = std::ranges::find_if(bakes, [&](const Held_bake& held) { return place == held.place && key->continues(*held.key); });
    const auto kept = [&](std::unique_ptr<material_bake> bake) {
        const auto& held = place ? bakes.insert(bakes.begin(), Held_bake{.place = *place, .key = key, .bake = std::move(bake)})->bake : bake;
        return render(held->work);
    };
    const auto edited = [&](std::shared_ptr<const Program> program) {
        auto held = std::move(*found);
        bakes.erase(found);
        const auto around = held.key->around == key->around ? std::nullopt : std::optional{environment};
        return held.bake->work.take(std::move(program), owner, around).and_then([&] { return kept(std::move(held.bake)); });
    };
    const auto created = [&](std::shared_ptr<const Program> program) {
        return Bake::make(std::move(program), {.bounds = domain, .owner = owner}, environment, place ? held_share : whole_share, scheduling_pace_shared).and_then(kept);
    };
    return std::move(instance).made().and_then([&](std::shared_ptr<const Program> program) {
        return graphics::materials::validate_program(*program, domain).and_then([&] { return found != bakes.end() ? edited(std::move(program)) : created(std::move(program)); });
    });
}

auto delivered(const graphics::scheduling::Memory& memory, Bake& bake, const material_domain& domain, const Progress& progress) -> std::expected<Surface_rows, Failure> {
    const auto texel = domain.placement.texel;
    return bake.measure(wanted_rows, progress).and_then([&](const std::optional<material_measure>& measure) -> std::expected<Surface_rows, Failure> {
        const auto visible = measure->most.surface.transmission.w > 0.0F ? measure->varying : measure->varying & ~material_wall_rows;
        const auto varying = measure->most.sheet_coverage > 0.0F ? visible | material_stored_rows(material_property_coat_height, material_property_sheet_height) : visible & ~sheet_rows;
        const auto described = [&](id<MTLTexture> _Nullable image) {
            return Surface_rows{.texel = measure->least, .row_mask = varying, .rows = image, .extent = {texel * static_cast<float>(domain.width), texel * static_cast<float>(domain.height)}};
        };
        const auto slices = static_cast<std::size_t>(std::popcount(varying));
        const Shape shape{.format = MTLPixelFormatRGBA32Float, .extent = MTLSizeMake(domain.width, domain.height, 1U), .slices = slices};
        const auto written = [&](id<MTLTexture> image) { return bake.write({.rows = image, .row_mask = varying}, progress).transform([&] { return described(image); }); };
        return slices == 0U ? std::expected<Surface_rows, Failure>{described(nil)} : texture(memory, shape).and_then(written);
    });
}

auto measured(const Library& library, const material_surface& stated, Surface_rows surface) -> std::expected<Surface_rows, Failure> {
    surface.depth = relief_depth(stated);
    const id<MTLTexture> _Nullable rows = surface.rows;
    const auto across = surface.extent.x;
    const auto down = surface.extent.y;
    const auto level_side = [](std::size_t side, std::size_t level) static { return std::max(side >> level, 1UZ); };
    const auto levels = full_levels(level_side(std::max(rows.width, rows.height), 1U));
    const auto ranged = [&] {
        Storing storing{.memory = library.queue->memory()};
        const auto ground = material_row_slice(surface.row_mask, coat_row);
        const auto layer = surface.varies(material_property_sheet_height) ? material_row_slice(surface.row_mask, material_row(material_property_sheet_height)) : ground;
        const auto format = layer == ground ? MTLPixelFormatRG32Float : MTLPixelFormatRGBA32Float;
        const id<MTLTexture> ranges = storing.image({.format = format, .extent = MTLSizeMake(level_side(rows.width, 1U), level_side(rows.height, 1U), 1U), .levels = levels});
        const id<MTLBuffer> whole = storing.room<packed_float2>(1U, MTLResourceStorageModeShared);
        const auto narrowed = [&](Schedule& schedule, std::size_t level) {
            return schedule.run(Pass{
                .kernel = {.name = "material_relief_ranges"},
                .grid = MTLSizeMake(level_side(ranges.width, level), level_side(ranges.height, level), 1U),
                .textures = {level == 0U ? rows : nil, level > 0U ? levels_of(ranges, level - 1U) : nil, levels_of(ranges, level)},
                .arguments = {{.slot = 0U, .value = bytes(simd_uint2{ground, layer})}, {.slot = 1U, .value = Range{.buffer = whole}}}
            });
        };
        return std::move(storing.outcome)
            .and_then([&] { return library.queue->submit([&](Schedule& schedule) { return each(std::views::indices(levels), [&](std::size_t level) { return narrowed(schedule, level); }); }); })
            .transform([&] {
                const auto found = borrowed(static_cast<const packed_float2*>(whole.contents)).value_or(packed_float2{});
                const auto farthest = surface.depth * std::max(std::abs(found.x), std::abs(found.y));
                surface.margin = margin_share * std::min(across / static_cast<float>(rows.width), down / static_cast<float>(rows.height));
                const bool stands = std::isfinite(farthest) && (farthest > surface.margin || layer != ground);
                surface.heights = stands ? packed_float2{surface.depth * found.x, surface.depth * found.y} : packed_float2{};
                surface.ranges = stands ? ranges : nil;
                return std::move(surface);
            });
    };
    surface.margin = bare_margin * std::max(across, down);
    return rows != nil && surface.depth > 0.0F && surface.varies(material_property_coat_height) ? ranged() : std::expected<Surface_rows, Failure>{std::move(surface)};
}

auto form_surface(const Library& library,
    const material_shape& shape,
    const material_surface& surface,
    std::size_t slot,
    packed_float2 extent,
    bool repeats,
    const std::optional<Bake_place>& place,
    std::multimap<std::uint64_t, std::shared_ptr<const Surface_rows>>& known,
    std::vector<Held_bake>& bakes,
    const Progress& progress) -> std::expected<std::shared_ptr<const Surface_rows>, Failure> {
    const auto depth = relief_depth(surface);
    const auto selected = [&](Surface_key key, const auto& matches, auto form) -> std::expected<std::shared_ptr<const Surface_rows>, Failure> {
        const auto digest = key.digest();
        const auto [first, last] = known.equal_range(digest);
        const auto found = std::ranges::find_if(first, last, [&](const auto& entry) { return *entry.second->key == key && matches(*entry.second); });
        const auto made = [&] {
            const auto shared = std::make_shared<const Surface_key>(std::move(key));
            return form(shared).transform([&](Surface_rows rows) {
                rows.key = shared;
                return known.emplace(digest, std::make_shared<const Surface_rows>(std::move(rows)))->second;
            });
        };
        return found != last ? std::expected<std::shared_ptr<const Surface_rows>, Failure>{found->second} : made();
    };
    const auto supplied = [&] {
        const bool named = shape.contents != 0U;
        const auto alike = [](const Surface_rows&) static { return true; };
        const auto stated = [&](const std::shared_ptr<const Surface_key>&) {
            return measured(library, surface, {.texel = surface.texel, .row_mask = surface.row_mask, .rows = surface.rows, .extent = extent});
        };
        const auto given = [&] { return Surface_key{.formed = Value_key{}.add(surface.texel, named ? nil : surface.rows, shape.contents, named ? slot : 0UZ, surface.row_mask, extent, depth)}; };
        return valid({{.holds = accepts_rows(library, surface.rows, surface.row_mask, MTLTextureUsageShaderRead),
                         .reason = "the row mask and readable floating point array do not describe the same rows on this device"}})
            .and_then([&] { return selected(given(), alike, stated); });
    };
    const auto baked = [&] {
        const auto& program = surface.program->state;
        const auto around = borrowed(surface.environment);
        const auto domain = domain_of(*surface.program, surface, extent, repeats);
        const Environment environment{around.value_or(material_environment{})};
        const auto rendered = [&](Bake& bake) {
            const auto finished = [&](Surface_rows rows) { return measured(library, surface, std::move(rows)); };
            return delivered(library.queue->memory(), bake, domain, progress).and_then(finished).transform([&](Surface_rows rows) {
                const bool outlined = bake.environment.outline.has_value();
                rows.program = program;
                rows.outlined = outlined ? bake.stages.program : nullptr;
                rows.inputs = bake.inputs();
                rows.source = outlined ? std::nullopt
                                       : std::optional{Sampled_surface{
                                             .program = bake.stages.program,
                                             .owner = bake.domain.owner,
                                             .domain = finest_of(domain),
                                             .environment = bake.environment,
                                             .spatial = shape.form != material_form_plane && bake.stages.evaluations.guided()
                                         }};
                return rows;
            });
        };
        const auto chosen = [&](Instanced instance) {
            const auto& stated = instance.stated;
            Surface_key key{
                .around = surroundings_of(shape, around, slot),
                .raises = environment.outline || environment.normals() != nil || environment.supplied(material_property_height) != nil,
            };
            key.formed.add(address_of(program), stated.object, stated.instance, stated.face, instance.images, instance.composed.has_value(), depth);
            key.domain.add(extent, surface.corner, domain.width, domain.height, repeats, shape.form != material_form_plane);
            const auto repeated = [&](const Surface_rows& rows) { return instance.repeats(*rows.effective()); };
            return selected(
                std::move(key), repeated, [&](const std::shared_ptr<const Surface_key>& kept) { return with_bake(std::move(instance), domain, environment, place, kept, bakes, rendered); });
        };
        return valid({{.holds = program->library.get() == &library, .reason = "the program belongs to another material library"},
                         {.holds = std::max(domain.width, domain.height) <= longest_side(library), .reason = "the maps exceed this device's resolution"},
                         {.holds = is_finite(surface.corner), .reason = "the bake needs a finite corner"}})
            .and_then([&] { return graphics::materials::validate_program(*program, domain); })
            .and_then([&] { return graphics::materials::validate_domain(library, domain, around.value_or(material_environment{})); })
            .and_then([&] { return graphics::materials::instanced(program, borrowed(surface.instance)); })
            .and_then(chosen);
    };
    return valid({{.holds = positive(extent), .reason = "maps state their finite positive extent in meters"}, {.holds = std::isfinite(depth), .reason = "the relief needs a finite depth"}})
        .and_then([&] { return surface.program != nullptr ? baked() : supplied(); });
}

auto is_sheet(const material_grid& grid) -> bool { return grid.form == material_form_positions || (grid.form == material_form_plane && !(grid.thickness > 0.0F)); }

auto part_of(const Placed_shape& shape, const Section& section) -> material_part {
    const auto& surface = *shape.surfaces[section.surface];
    const bool sheet = is_sheet(shape.grid);
    return {
        .uniform_texel = surface.texel,
        .rows = handle_of(surface.rows),
        .varying = surface.rows != nil ? surface.row_mask : 0U,
        .vertices = section.vertices,
        .strands = section.strands,
        .indices = section.indices,
        .objects = section.objects,
        .rims = section.rims,
        .ranges = handle_of(surface.ranges),
        .heights = surface.heights,
        .margin = surface.margin,
        .depth = surface.depth,
        .extent = surface.extent,
        .material = shape.materials[section.surface],
        .flags = static_cast<material_part_flags>((sheet ? material_part_flags_sheet : 0U) | (surface.is_pane(sheet) ? material_part_flags_pane : 0U)),
        .fiber = shape.fiber
    };
}

// --- [PLACEMENT]

MEANING("Rotation a record states, none where it states all 0") auto rotation_of(packed_quaternion turn) -> simd_quatf {
    const simd_float4 held{turn.x, turn.y, turn.z, turn.w};
    return simd_length_squared(held) > 0.0F ? simd_normalize(simd_quaternion(held)) : simd_quaternion(0.0F, 0.0F, 0.0F, 1.0F);
}

auto frame_of(const material_shape& shape) -> Affine {
    const auto rotation = simd_matrix3x3(rotation_of(shape.turn));
    const auto standing = [&](const mesh_frame& frame) {
        return Affine{.axes = simd_mul(rotation, simd_matrix(unpacked(frame.x), unpacked(frame.y), unpacked(frame.z))), .origin = simd_mul(rotation, unpacked(frame.origin)) + unpacked(shape.center)};
    };
    const auto* const body = shape.form == material_form_mesh && shape.mesh != nullptr ? shape.mesh->frame : nullptr;
    return borrowed(body).transform(standing).value_or(Affine{.axes = rotation, .origin = unpacked(shape.center)});
}

auto unit_lengths(const material_shape& shape) -> packed_float3 {
    const auto lengths = [](const mesh_frame& frame) static { return packed_float3{.x = simd_length(unpacked(frame.x)), .y = simd_length(unpacked(frame.y)), .z = simd_length(unpacked(frame.z))}; };
    return borrowed(shape.mesh->frame).transform(lengths).value_or(packed(simd_float3(1.0F)));
}

auto described(const Affine& frame) -> material_frame {
    return {.axes = {.c0 = packed(frame.axes.columns[0]), .c1 = packed(frame.axes.columns[1]), .c2 = packed(frame.axes.columns[2])}, .origin = packed(frame.origin)};
}

auto joined(const material_bounds& first, const material_bounds& second) -> material_bounds {
    return {.least = packed(simd_min(unpacked(first.least), unpacked(second.least))), .most = packed(simd_max(unpacked(first.most), unpacked(second.most)))};
}

auto around(packed_float3 point, float radius) -> material_bounds {
    const auto at = unpacked(point);
    return is_finite(point) ? material_bounds{.least = packed(at - radius), .most = packed(at + radius)} : nowhere;
}

auto corner_of(const material_bounds& held, std::uint32_t at) -> simd_float3 {
    return {(at & 1U) != 0U ? held.most.x : held.least.x, (at & 2U) != 0U ? held.most.y : held.least.y, (at & 4U) != 0U ? held.most.z : held.least.z};
}

auto placed_bounds(const material_bounds& held, const material_frame& frame) -> material_bounds {
    const auto axes = simd_matrix(unpacked(frame.axes.c0), unpacked(frame.axes.c1), unpacked(frame.axes.c2));
    const auto corner = [&](std::uint32_t at) { return around(packed(simd_mul(axes, corner_of(held, at)) + unpacked(frame.origin)), 0.0F); };
    return std::ranges::fold_left(std::views::indices(8U) | std::views::transform(corner), nowhere, joined);
}

// --- [FORM_KEYS]

auto grid_of(const material_shape& shape, const Surface_rows& surface) -> material_grid {
    const auto size = unset(shape.size) ? surface.extent : shape.size;
    const auto positions = shape.form == material_form_positions ? shape.positions : nil;
    const auto most = positions == nil && surface.is_raised() ? raised_cells : std::numeric_limits<std::uint32_t>::max();
    const auto natural = positions != nil ? std::min(static_cast<std::uint32_t>(std::max(positions.width, positions.height)), most_usual_cells) : smooth_cells;
    const auto cells = std::min(shape.cells != 0U ? shape.cells : natural, most);
    const auto longest = std::max(size.x, size.y);
    const auto along = [&](float side) { return whole(static_cast<float>(cells) * (side / longest)) + 1U; };
    const auto face = std::max(cells / material_cube_columns, 1U) + 1U;
    const bool cube = shape.form == material_form_cube;
    return {
        .form = shape.form,
        .columns = cube ? material_cube_columns * face : along(size.x),
        .rows = cube ? material_cube_rows * face : along(size.y),
        .origin = shape.origin,
        .size = size,
        .thickness = shape.thickness,
        .rounding = shape.rounding > 0.0F ? shape.rounding : usual_rounding,
        .height = surface.is_raised() ? 0.0F : surface.depth * surface.texel.coat_height
    };
}

auto form_key(const material_shape& shape, const Placed_shape& placed) -> Form_key {
    const bool raised = placed.is_raised();
    Form_key key{};
    const auto gridded = [&] {
        const auto& surface = *placed.surfaces.front();
        const bool sheet = is_sheet(placed.grid);
        const bool supplied = shape.form == material_form_positions;
        const bool walled = raised && !sheet && shape.form == material_form_plane;
        key.topology.add(placed.grid, supplied && shape.contents == 0U ? shape.positions : nil, supplied ? shape.contents : 0U, raised, surface.is_opaque(sheet), walled ? surface.heights.x : 0.0F);
    };
    const auto triangles = [&] {
        const auto& mesh = *shape.mesh;
        key.topology.add(shape.form, shape.contents, mesh.vertex_count, mesh.triangle_count, unit_lengths(shape));
        key.topology.add(mesh.normals != nullptr, mesh.coordinates != nullptr, mesh.slots != nullptr, mesh.parts != nullptr);
        std::ranges::for_each(placed.surfaces, [&](const auto& surface) { key.topology.add(surface->extent, surface->is_opaque(false), surface->is_raised()); });
    };
    const auto fibers = [&] { key.topology.add(shape.form, shape.contents, shape.point_count, shape.segment_count); };
    by_form(shape.form, gridded, triangles, fibers);
    std::ranges::for_each(placed.surfaces | std::views::take(raised ? std::ssize(placed.surfaces) : 0), [&](const auto& surface) { key.relief.add(surface->heights, surface->margin); });
    return key;
}

auto slots_of(const mesh_body& mesh, std::size_t count) {
    return [named = borrowed(mesh.slots, mesh.triangle_count), count](std::uint32_t triangle) { return named.empty() ? 0UZ : std::min(std::size_t{named[triangle]}, count - 1U); };
}

auto columns_of(const material_shape& shape, std::size_t slots) -> Body_columns {
    const auto none = [] static { return Body_columns{}; };
    const auto grouped = [&] {
        const auto& mesh = *shape.mesh;
        const auto slot_of = slots_of(mesh, slots);
        const auto parts = borrowed(mesh.parts, mesh.triangle_count);
        std::vector<std::vector<std::uint32_t>> groups(slots);
        std::ranges::for_each(std::views::indices(static_cast<std::uint32_t>(mesh.triangle_count)), [&](std::uint32_t triangle) { groups[slot_of(triangle)].push_back(triangle); });
        Body_columns made{.order = groups | std::views::join | std::ranges::to<std::vector>()};
        made.parts.assign_range(made.order | std::views::take(std::ssize(parts)) | std::views::transform([&](std::uint32_t triangle) { return parts[triangle]; }));
        made.sections.assign_range(std::views::zip(std::views::indices(slots), groups) | std::views::filter([](const auto& group) static {
            return !std::get<1>(group).empty();
        }) | std::views::transform([](const auto& group) static { return Section{.surface = std::get<0>(group), .triangles = std::get<1>(group).size()}; }));
        return made;
    };
    return by_form(shape.form, none, grouped, none);
}

auto lists_of(const material_shape& shape, const Body_columns& columns [[clang::lifetimebound]]) -> std::array<std::span<const std::byte>, listed_columns> {
    const auto listed = [](const auto&... lists) static { return std::array<std::span<const std::byte>, listed_columns>{std::as_bytes(lists)...}; };
    const auto triangles = [&] {
        const auto& mesh = *shape.mesh;
        const auto corners = triangle_corners * mesh.triangle_count;
        return listed(borrowed(mesh.positions, mesh.vertex_count),
            borrowed(mesh.triangles, corners),
            borrowed(mesh.normals, corners),
            borrowed(mesh.coordinates, corners),
            std::span{columns.order}.first(mesh.slots != nullptr ? columns.order.size() : 0UZ),
            std::span{columns.parts});
    };
    const auto fibers = [&] { return listed(borrowed(shape.points, shape.point_count), borrowed(shape.segments, shape.segment_count)); };
    return by_form(shape.form, listed, triangles, fibers);
}

auto same_topology(const Form& held, const material_shape& shape, const Placed_shape& placed) -> bool {
    const auto repeated = [&] {
        const auto columns = columns_of(shape, placed.surfaces.size());
        const auto counted = [](const Section& section) static { return std::pair{section.surface, section.triangles}; };
        const auto same = [](const auto& entry) static {
            const auto& [buffer, stated] = entry;
            return std::ranges::equal(borrowed(static_cast<const std::byte*>(buffer.contents), stated.size()), stated);
        };
        return (columns.sections.empty() || std::ranges::equal(held.sections, columns.sections, {}, counted, counted))
               && std::ranges::all_of(std::views::zip(held.columns, lists_of(shape, columns)), same);
    };
    return held.key.topology == placed.key.topology && (shape.contents != 0U || repeated());
}

// --- [FORMS]

auto triangles_of(const Section& section, const material_grid& grid) -> MTL4AccelerationStructureGeometryDescriptor* {
    const auto corners = triangle_corners * section.triangles;
    const auto vertices = section.indices != 0U ? std::size_t{grid.columns} * grid.rows : corners;
    MTL4AccelerationStructureTriangleGeometryDescriptor* const geometry = [MTL4AccelerationStructureTriangleGeometryDescriptor new];
    geometry.vertexBuffer = MTL4BufferRange{section.vertices, vertices * sizeof(material_vertex)};
    geometry.vertexStride = sizeof(material_vertex);
    geometry.indexBuffer = section.indices != 0U ? MTL4BufferRange{section.indices, corners * sizeof(std::uint32_t)} : MTL4BufferRange{};
    geometry.indexType = MTLIndexTypeUInt32;
    geometry.triangleCount = section.triangles;
    return geometry;
}

auto boxes_of(id<MTLBuffer> boxes, std::size_t first, std::size_t count) -> MTL4AccelerationStructureGeometryDescriptor* {
    constexpr auto stride = 2U * sizeof(packed_float3);
    MTL4AccelerationStructureBoundingBoxGeometryDescriptor* const geometry = [MTL4AccelerationStructureBoundingBoxGeometryDescriptor new];
    geometry.boundingBoxBuffer = MTL4BufferRange{boxes.gpuAddress + stride * first, stride * count};
    geometry.boundingBoxStride = stride;
    geometry.boundingBoxCount = count;
    geometry.intersectionFunctionTableOffset = 1U;
    return geometry;
}

auto structured(NSArray<MTL4AccelerationStructureGeometryDescriptor*>* geometry, bool refits) -> MTL4PrimitiveAccelerationStructureDescriptor* {
    MTL4PrimitiveAccelerationStructureDescriptor* const described = [MTL4PrimitiveAccelerationStructureDescriptor new];
    described.geometryDescriptors = geometry;
    described.usage = refits ? MTLAccelerationStructureUsageRefit : MTLAccelerationStructureUsageNone;
    return described;
}

auto describe_form(const Library& library, const Placed_shape& placed, Pending_form pending) -> std::expected<Pending_form, Failure> {
    const bool raised = placed.is_raised();
    const auto count = std::ranges::fold_left(pending.form.sections | std::views::transform(&Section::triangles), 0UZ, std::plus{});
    const auto arranged = [&](id<MTLBuffer> boxes) {
        NSMutableArray<MTL4AccelerationStructureGeometryDescriptor*>* const geometry = [NSMutableArray arrayWithCapacity:pending.form.sections.size()];
        auto first = 0UZ;
        const auto boxed = [&](const Section& section) {
            pending.passes.push_back(Pass{
                .kernel = {.name = "material_relief_boxes"},
                .grid = MTLSizeMake(section.triangles, 1U, 1U),
                .arguments = {{.slot = 0U, .value = Range{.buffer = boxes, .offset = 2U * sizeof(packed_float3) * first}}, {.slot = 1U, .value = bytes(part_of(placed, section))}},
                .reached = pending.form.reached
            });
            return boxes_of(boxes, first, section.triangles);
        };
        std::ranges::for_each(pending.form.sections, [&](const Section& section) {
            MTL4AccelerationStructureGeometryDescriptor* const described = raised ? boxed(section) : triangles_of(section, placed.grid);
            described.opaque = placed.surfaces[section.surface]->is_opaque(is_sheet(placed.grid));
            [geometry addObject:described];
            first += section.triangles;
        });
        pending.supplied.append_range(filled(boxes));
        pending.descriptor = structured(geometry, raised);
        pending.heights = placed.heights();
        return std::move(pending);
    };
    const auto room = [&] { return buffer(library.queue->memory(), std::saturating_mul(2U * sizeof(packed_float3), count)); };
    return (raised ? room() : std::expected<id<MTLBuffer>, Failure>{nil}).transform(arranged);
}

// --- [RIMS]

auto leaning(std::span<const Body_corner> corners, std::size_t at, simd_float3 aside) -> packed_float2 {
    const auto triangle = corners.subspan(at / triangle_corners * triangle_corners, triangle_corners);
    const simd_float3 second = triangle[1].point - triangle[0].point;
    const simd_float3 third = triangle[2].point - triangle[0].point;
    const simd_float3 normal = simd_cross(second, third);
    const auto area = std::max(simd_length_squared(normal), std::numeric_limits<float>::min());
    return packed_float2{simd_dot(simd_cross(aside, third), normal) / area, simd_dot(simd_cross(second, aside), normal) / area};
}

auto rims_of(std::span<const Body_corner> corners) -> std::vector<material_rim> {
    struct Edge {
        std::array<std::uint32_t, 2> ends;
        std::uint32_t corner;
    };

    const auto place = [&](std::uint32_t at) {
        const simd_float3 point = corners[at].point + 0.0F;
        return std::array{std::bit_cast<std::uint32_t>(point.x), std::bit_cast<std::uint32_t>(point.y), std::bit_cast<std::uint32_t>(point.z)};
    };
    const auto numbers = std::views::indices(static_cast<std::uint32_t>(corners.size()));
    std::vector<material_rim> rims(corners.size() / triangle_corners);
    std::vector<std::uint32_t> smooth(corners.size());
    auto order = numbers | std::ranges::to<std::vector>();
    std::ranges::sort(order, {}, place);

    // --- [CORNERS]

    std::ranges::for_each(order | std::views::chunk_by([&](std::uint32_t one, std::uint32_t other) { return place(one) == place(other); }), [&](const auto& joined) -> void {
        std::vector<std::uint32_t> faces{};
        std::ranges::for_each(joined, [&](std::uint32_t at) {
            const auto& corner = corners[at];
            const auto known = std::ranges::find_if(faces, [&](std::uint32_t face) { return corners[face].raised == corner.raised && simd_dot(corners[face].outward, corner.outward) > same_facing; });
            const bool met = known != faces.end();
            smooth[at] = met ? *known : at;
            faces.insert(faces.end(), met ? 0U : 1U, at);
        });
        const auto lacking = [&](simd_float3 way, std::uint32_t face) { return static_cast<float>(corners[face].raised) - simd_dot(way, corners[face].outward); };
        const auto swept = [&](simd_float3 held, std::uint32_t) {
            return std::ranges::fold_left(faces, held, [&](simd_float3 way, std::uint32_t face) { return simd_float3{way + lacking(way, face) * corners[face].outward}; });
        };
        const auto way = std::ranges::fold_left(std::views::indices(miter_sweeps), simd_float3(0.0F), swept);
        const bool meets = faces.size() > 1U && simd_length(way) < longest_miter && std::ranges::all_of(faces, [&](std::uint32_t face) { return std::abs(lacking(way, face)) < miter_error; });
        std::ranges::for_each(joined, [&](std::uint32_t at) {
            std::span{rims[at / triangle_corners].lean}[at % triangle_corners] = meets && corners[at].raised ? leaning(corners, at, way - corners[at].outward) : packed_float2{};
        });
    });

    // --- [EDGES]

    auto edges = numbers | std::views::transform([&](std::uint32_t corner) {
        const auto first = corner / 3U * 3U;
        const auto [low, high] = std::minmax({smooth[first + (corner + 1U) % 3U], smooth[first + (corner + 2U) % 3U]});
        return Edge{.ends = {low, high}, .corner = corner};
    }) | std::ranges::to<std::vector>();
    std::ranges::sort(edges, {}, &Edge::ends);
    std::ranges::for_each(edges | std::views::chunk_by([](const Edge& one, const Edge& other) static { return one.ends == other.ends; }), [&](const auto& joined) -> void {
        const auto shared = std::ranges::distance(joined) > 1 ? 1U : 0U;
        std::ranges::for_each(joined, [&](const Edge& edge) {
            auto& flags = rims[edge.corner / 3U].flags;
            flags = static_cast<material_rim_flags>(std::to_underlying(flags) | shared << edge.corner % 3U);
        });
    });
    return rims;
}

// --- [BASES]

auto pend_grid(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    const auto& grid = placed.grid;
    const auto positions = shape.form == material_form_positions ? shape.positions : nil;
    const auto triangles = 2UZ * (grid.columns - 1U) * (grid.rows - 1U);
    Storing storing{.memory = library.queue->memory()};
    const id<MTLBuffer> vertices = storing.room<material_vertex>(std::size_t{grid.columns} * grid.rows, MTLResourceStorageModeShared);
    const id<MTLBuffer> indices = storing.room<std::uint32_t>(std::saturating_mul(triangle_corners, triangles));
    return std::move(storing.outcome).transform([&] {
        return Pending_form{
            .form =
                {.sections = {{.triangles = triangles, .vertices = vertices.gpuAddress, .indices = indices.gpuAddress}}, .reached = {vertices, indices}, .vertices = vertices, .positions = positions},
            .passes = {Pass{
                .kernel = {.name = "material_grid_mesh"},
                .grid = MTLSizeMake(grid.columns, grid.rows, 1U),
                .textures = {positions},
                .arguments = {{.slot = 0U, .value = Range{.buffer = vertices}}, {.slot = 1U, .value = Range{.buffer = indices}}, {.slot = 2U, .value = bytes(grid)}}
            }}
        };
    });
}

auto pend_plane(const Library& library, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    const auto& grid = placed.grid;
    const auto& surface = *placed.surfaces.front();
    const auto x = 0.5F * grid.size.x;
    const auto y = 0.5F * grid.size.y;
    const auto low = -grid.thickness;
    const auto high = std::max(surface.is_raised() ? surface.heights.x : grid.height, low);
    const auto wall = [&](float from_x, float from_y, float to_x, float to_y) {
        return Body_side{
            .corners = {simd_float3{from_x, from_y, low}, simd_float3{to_x, to_y, low}, simd_float3{to_x, to_y, high}, simd_float3{from_x, from_y, high}},
            .outward = simd_normalize(simd_float3{to_y - from_y, from_x - to_x, 0.0F})
        };
    };
    const auto face = grid.height;
    std::vector<Body_side> sides{
        {.corners = {simd_float3{-x, -y, face}, simd_float3{x, -y, face}, simd_float3{x, y, face}, simd_float3{-x, y, face}},
            .outward = {0.0F, 0.0F, 1.0F},
            .flags = static_cast<material_rim_flags>(0U)}
    };
    const auto closed = [&] {
        const Body_side back{.corners = {simd_float3{x, -y, low}, simd_float3{-x, -y, low}, simd_float3{-x, y, low}, simd_float3{x, y, low}}, .outward = {0.0F, 0.0F, -1.0F}};
        return std::vector{wall(x, -y, x, y), wall(x, y, -x, y), wall(-x, y, -x, -y), wall(-x, -y, x, -y), back};
    };
    sides.append_range(is_sheet(grid) ? std::vector<Body_side>{} : closed());
    const auto corner = [&](const Body_side& side, std::size_t at) {
        const auto point = side.corners[at];
        return material_vertex{
            .position = packed(point),
            .outward = packed(side.outward),
            .place = packed_float2{grid.origin.x + x + point.x, grid.origin.y + y - point.y},
            .rise = (side.flags & material_rim_flags_plain) != 0U ? 0.0F : 1.0F
        };
    };
    const auto cornered = [&](const Body_side& side) { return std::array{corner(side, 0U), corner(side, 1U), corner(side, 2U), corner(side, 0U), corner(side, 2U), corner(side, 3U)}; };
    const auto ended = [](const Body_side& side) static {
        const auto joined = [&](material_rim_flags diagonal) { return material_rim{.flags = static_cast<material_rim_flags>(std::to_underlying(side.flags) | std::to_underlying(diagonal))}; };
        return std::array{joined(material_rim_flags_second), joined(material_rim_flags_third)};
    };
    Storing storing{.memory = library.queue->memory()};
    const id<MTLBuffer> vertices = storing.copy(sides | std::views::transform(cornered) | std::views::join | std::ranges::to<std::vector>());
    const id<MTLBuffer> rims = storing.copy(sides | std::views::transform(ended) | std::views::join | std::ranges::to<std::vector>());
    return std::move(storing.outcome).transform([&] {
        return Pending_form{.form = {.sections = {{.triangles = 2U * sides.size(), .vertices = vertices.gpuAddress, .rims = rims.gpuAddress}}, .reached = {vertices, rims}, .vertices = vertices}};
    });
}

auto body_corners(const mesh_body& mesh, simd_float3 scale, std::span<const std::uint32_t> order, auto raised) -> std::vector<Body_corner> {
    const auto positions = borrowed(mesh.positions, mesh.vertex_count);
    const auto corners = borrowed(mesh.triangles, triangle_corners * mesh.triangle_count);
    const auto normals = borrowed(mesh.normals, corners.size());
    const auto cornered = [&](std::uint32_t triangle) {
        const auto first = triangle_corners * triangle;
        const auto point = [&](std::size_t at) { return simd_float3{scale * unpacked(positions[corners[first + at]])}; };
        const auto facing = simd_cross(point(1U) - point(0U), point(2U) - point(0U));
        const auto corner = [&](std::size_t at) {
            const simd_float3 outward = normals.empty() ? facing : simd_float3{unpacked(normals[first + at]) / scale};
            return Body_corner{.point = point(at), .outward = simd_length_squared(outward) > 0.0F ? simd_normalize(outward) : outward, .raised = raised(triangle)};
        };
        return std::array{corner(0U), corner(1U), corner(2U)};
    };
    return order | std::views::transform(cornered) | std::views::join | std::ranges::to<std::vector>();
}

auto pend_mesh(const Library& library, const material_shape& shape, const Placed_shape& placed) -> std::expected<Pending_form, Failure> {
    const auto& mesh = *shape.mesh;
    const auto columns = columns_of(shape, placed.surfaces.size());
    const auto scale = unit_lengths(shape);
    const auto ended = [&] {
        const auto slot_of = slots_of(mesh, placed.surfaces.size());
        return rims_of(body_corners(mesh, unpacked(scale), columns.order, [&](std::uint32_t triangle) { return placed.surfaces[slot_of(triangle)]->is_raised(); }));
    };
    Storing storing{.memory = library.queue->memory()};
    std::array<id<MTLBuffer> _Nullable, listed_columns> lists{};
    std::ranges::transform(lists_of(shape, columns), lists.begin(), [&](std::span<const std::byte> list) { return list.empty() ? nil : storing.copy(list); });
    const auto& [positions, triangles, normals, coordinates, order, objects] = lists;
    const id<MTLBuffer> rims = placed.is_raised() ? storing.copy(ended()) : nil;
    const id<MTLBuffer> vertices = storing.room<material_vertex>(triangle_corners * mesh.triangle_count, MTLResourceStorageModeShared);
    const auto arranged = [&] {
        Pending_form pending{
            .form =
                {.reached = {std::from_range, std::array{filled(vertices), filled(objects), filled(rims)} | std::views::join},
                    .vertices = vertices,
                    .columns = shape.contents == 0U ? lists : std::array<id<MTLBuffer> _Nullable, listed_columns>{}},
            .supplied = {std::from_range, lists | std::views::transform(filled<id<MTLBuffer>>) | std::views::join}
        };
        auto first = 0UZ;
        std::ranges::for_each(columns.sections, [&](const Section& section) {
            const auto offset = triangle_corners * sizeof(material_vertex) * first;
            const auto beside = [&](id<MTLBuffer> _Nullable list, std::size_t stride) { return list != nil ? list.gpuAddress + stride * first : 0U; };
            const auto& surface = *placed.surfaces[section.surface];
            const material_triangles body{
                .positions = positions.gpuAddress,
                .corners = triangles.gpuAddress,
                .normals = normals != nil ? normals.gpuAddress : 0U,
                .coordinates = coordinates != nil ? coordinates.gpuAddress : 0U,
                .order = beside(order, sizeof(std::uint32_t)),
                .extent = surface.extent,
                .scale = scale,
                .rise = surface.is_raised() ? 1.0F : 0.0F
            };
            pending.passes.push_back(Pass{
                .kernel = {.name = "material_body_mesh"},
                .grid = MTLSizeMake(section.triangles, 1U, 1U),
                .arguments = {{.slot = 0U, .value = Range{.buffer = vertices, .offset = offset}}, {.slot = 1U, .value = bytes(body)}},
                .reached = pending.supplied
            });
            auto& made = pending.form.sections.emplace_back(section);
            made.vertices = vertices.gpuAddress + offset;
            made.objects = beside(objects, sizeof(std::uint32_t));
            made.rims = beside(rims, sizeof(material_rim));
            first += section.triangles;
        });
        return pending;
    };
    return std::move(storing.outcome).transform(arranged);
}

// --- [STRANDS]

auto strand_depths(std::span<const material_strand_point> controls, std::span<const std::uint32_t> starts, const material_strand_grid& grid) -> std::vector<packed_float3x3> {
    struct Cell {
        float density;
        simd_float3 squares;
        simd_float3 products;

        auto projected(simd_float3 way) const -> float {
            const auto along = simd_dot(squares, way * way) + 2.0F * simd_dot(products, way * way.yzx);
            return std::sqrt(density * std::max(0.0F, density - along));
        }
    };

    const auto& [_, _, origin, pitch, columns, rows, layers] = grid;
    const auto volume = columns * rows * layers;
    const auto index = [&](std::uint32_t x, std::uint32_t y, std::uint32_t z) { return x + columns * (y + rows * z); };
    const auto cell = [](float distance, std::uint32_t size) static { return std::min(static_cast<std::uint32_t>(std::max(distance, 0.0F)), size - 1U); };
    std::vector<Cell> cells(volume);
    std::ranges::for_each(starts, [&](std::uint32_t first) {
        const auto point = [&](std::size_t offset) {
            const auto& at = controls[first + offset];
            const auto place = (unpacked(at.position) - unpacked(origin)) / pitch;
            return simd_float4{place.x, place.y, place.z, at.radius / pitch};
        };
        const auto from = point(1U);
        const auto to = point(2U);
        const auto entering = 0.5F * (to - point(0U));
        const auto leaving = 0.5F * (point(3U) - from);
        const auto bend = 3.0F * (to - from) - 2.0F * entering - leaving;
        const auto turn = entering + leaving - 2.0F * (to - from);
        const auto speed = std::max({simd_length(entering.xyz), simd_length(entering.xyz + bend.xyz), simd_length(leaving.xyz)});
        const auto pieces = whole(std::ceil(speed));
        const auto along = [&](float t) { return from + t * (entering + t * (bend + t * turn)); };
        std::ranges::for_each(std::views::indices(pieces), [&](std::uint32_t piece) {
            const auto start = along(static_cast<float>(piece) / static_cast<float>(pieces));
            const auto end = along(static_cast<float>(piece + 1U) / static_cast<float>(pieces));
            const auto middle = 0.5F * (start + end);
            const auto span = end.xyz - start.xyz;
            const auto length = simd_length(span);
            const auto axis = length > 0.0F ? span / length : simd_float3(0.0F);
            const auto density = 2.0F * std::max(middle.w, 0.0F) * length;
            auto& at = cells[index(cell(middle.x, columns), cell(middle.y, rows), cell(middle.z, layers))];
            at.density += density;
            at.squares += density * axis * axis;
            at.products += density * axis * axis.yzx;
        });
    });

    std::vector<packed_float3x3> depths(volume);
    std::vector<float> through(volume);
    constexpr auto neighbors = 27;
    constexpr std::array weights{1.0F / 21.0F, 4.0F / 105.0F, 9.0F / 280.0F};
    auto directions = std::views::indices(neighbors) | std::views::filter([](int direction) static { return direction != neighbors / 2; });
    std::ranges::for_each(directions, [&](int direction) {
        const auto x = direction % 3 - 1;
        const auto y = direction / 3 % 3 - 1;
        const auto z = direction / 9 - 1;
        const bool backward = direction > neighbors / 2;
        const simd_float3 offset{static_cast<float>(x), static_cast<float>(y), static_cast<float>(z)};
        const auto distance = simd_length(offset);
        const auto way = offset / distance;
        const auto weight = weights[static_cast<std::size_t>(x * x + y * y + z * z - 1)];
        std::ranges::for_each(std::views::indices(volume), [&](std::uint32_t order) {
            const auto at = backward ? volume - order - 1U : order;
            const auto next_x = at % columns + static_cast<std::uint32_t>(x);
            const auto next_y = at / columns % rows + static_cast<std::uint32_t>(y);
            const auto next_z = at / (columns * rows) + static_cast<std::uint32_t>(z);
            const auto beyond = next_x < columns && next_y < rows && next_z < layers ? through[index(next_x, next_y, next_z)] : 0.0F;
            const auto crossed = distance * cells[at].projected(way);
            through[at] = beyond + crossed;
            const auto share = weight * std::log1p(beyond + 0.5F * crossed);
            auto& depth = depths[at];
            depth.c0 = packed(unpacked(depth.c0) + share * (7.5F * way * way - 1.5F));
            depth.c1 = packed(unpacked(depth.c1) + share * 15.0F * way * way.yzx);
            depth.c2 = packed(unpacked(depth.c2) + share * 3.0F * way);
        });
    });

    return depths;
}

auto pend_strands(const Library& library, const material_shape& shape) -> std::expected<Pending_form, Failure> {
    constexpr float radii_per_cell = 16.0F;
    constexpr float cells_across = 64.0F;
    const auto controls = borrowed(shape.points, shape.point_count);
    const auto starts = borrowed(shape.segments, shape.segment_count);
    const auto reach = [](const material_strand_point& at) static { return around(at.position, at.radius); };
    const auto bounds = std::ranges::fold_left(controls | std::views::transform(reach), nowhere, joined);
    const auto extent = unpacked(bounds.most) - unpacked(bounds.least);
    const auto radius = std::ranges::max(controls | std::views::transform(&material_strand_point::radius));
    const auto pitch = std::max({radii_per_cell * radius, simd_reduce_max(extent) / cells_across, std::numeric_limits<float>::min()});
    const auto count = [&](float length) { return whole(std::ceil(length / pitch)); };
    const auto arranged = [&](id<MTLBuffer> points, id<MTLBuffer> segments, id<MTLBuffer> shade, id<MTLBuffer> strands) {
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
        return Pending_form {
            .form =
                {.sections = {{.strands = strands.gpuAddress, .indices = segments.gpuAddress}},
                    .reached = {points, segments, shade, strands},
                    .columns = {shape.contents == 0U ? points : nil, shape.contents == 0U ? segments : nil},
                    .bounds = bounds},
            .descriptor = structured(@[ geometry ], false)
        };
    };
    return valid({{.holds = std::isfinite(pitch), .reason = "the strands span more than a finite grid"}}).and_then([&] {
        Storing storing{.memory = library.queue->memory()};
        const id<MTLBuffer> points = storing.copy(controls);
        const id<MTLBuffer> segments = storing.copy(starts);
        material_strand_grid grid{.points = points.gpuAddress, .origin = bounds.least, .pitch = pitch, .columns = count(extent.x), .rows = count(extent.y), .layers = count(extent.z)};
        const id<MTLBuffer> shade = storing.copy(strand_depths(controls, starts, grid));
        grid.depths = shade.gpuAddress;
        const id<MTLBuffer> strands = storing.copy(std::array{grid});
        return std::move(storing.outcome).transform([&] { return arranged(points, segments, shade, strands); });
    });
}

auto pend(const Library& library, const material_shape& shape, const Placed_shape& placed, const std::shared_ptr<const Form>& source) -> std::expected<Pending_form, Failure> {
    const auto gridded = [&] { return shape.form == material_form_plane ? pend_plane(library, placed) : pend_grid(library, shape, placed); };
    const auto made = [&] { return by_form(shape.form, gridded, [&] { return pend_mesh(library, shape, placed); }, [&] { return pend_strands(library, shape); }); };
    return (source != nullptr ? std::expected<Pending_form, Failure>{Pending_form{.form = *source, .source = source}} : made()).and_then([&](Pending_form pending) {
        pending.form.key = placed.key;
        return pending.descriptor != nil ? std::expected<Pending_form, Failure>{std::move(pending)} : describe_form(library, placed, std::move(pending));
    });
}

auto outlined(Form form, packed_float2 heights) -> Form {
    const auto reach = [&](const material_vertex& at) {
        const auto raised = [&](float height) { return around(packed(unpacked(at.position) + at.rise * height * unpacked(at.outward)), 0.0F); };
        return joined(raised(heights.x), raised(heights.y));
    };
    const auto bounded = [&](id<MTLBuffer> vertices) {
        const auto points = borrowed(static_cast<const material_vertex*>(vertices.contents), vertices.length / sizeof(material_vertex));
        return std::ranges::fold_left(points | std::views::transform(reach), nowhere, joined);
    };
    form.bounds = filled(form.vertices).transform(bounded).value_or(form.bounds);
    return form;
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
    return library.queue->memory().allocate<id<MTLAccelerationStructure>>(length, [&] { return [device newAccelerationStructureWithSize:length]; });
}

auto build_forms(const Library& library, std::vector<Pending_form>& pending) -> std::expected<void, Failure> {
    const auto device = library.device();
    const auto scratch_of = [&](const Pending_form& held) {
        const auto sizes = [device accelerationStructureSizesWithDescriptor:held.descriptor];
        return static_cast<std::size_t>(held.source != nullptr ? sizes.refitScratchBufferSize : sizes.buildScratchBufferSize);
    };
    const auto length = std::ranges::fold_left(pending | std::views::transform(scratch_of), 0UZ, std::ranges::max);
    const auto opened = [&](Pending_form& held) { return structure_of(library, held.descriptor).transform([&](id<MTLAccelerationStructure> structure) { held.form.structure = structure; }); };
    const auto built = [&](id<MTLBuffer> scratch) {
        return library.queue->submit([&](Schedule& schedule) {
            return each(pending | std::views::transform(&Pending_form::passes) | std::views::join, [&](const Pass& pass) { return schedule.run(pass); }).and_then([&] {
                return each(pending, [&](const Pending_form& held) {
                    auto read = held.form.reached;
                    read.append_range(held.supplied);
                    return schedule.run(structure_built(held.form.structure, held.descriptor, scratch, std::move(read), held.source != nullptr ? std::optional{held.source->structure} : std::nullopt));
                });
            });
        });
    };
    const auto bounded = [](Pending_form& held) static { held.form = outlined(std::move(held.form), held.heights); };
    return each(pending, opened).and_then([&] { return buffer(library.queue->memory(), length); }).and_then(built).transform([&] { std::ranges::for_each(pending, bounded); });
}

auto make_tables(const Library& library, std::span<const Placed_shape> placed, std::vector<std::shared_ptr<const Form>> forms, std::optional<const Tables&> prior) -> std::expected<Tables, Failure> {
    const auto count = std::ranges::fold_left(forms, 0UZ, [](std::size_t held, const auto& form) static { return std::saturating_add(held, form->sections.size()); });
    std::vector<material_shape_instance> instances{};
    std::vector<material_part> parts{};
    const auto corners = std::make_shared<std::vector<packed_float3>>();
    Tables tables{};
    std::set<id<MTLAllocation>> indirect{};
    const auto retain = [&](const auto& surface) {
        tables.inputs.insert_range(surface->inputs);
        tables.inputs.insert_range(filled(surface->rows));
        tables.inputs.insert_range(filled(surface->ranges));
        std::ranges::for_each(borrowed(surface->program.get()), [&](const Program& program) {
            tables.inputs.insert_range(program.images);
            tables.inputs.insert_range(surface->effective()->images);
        });
    };
    const auto append = [&](const auto& entry) {
        const auto& [shape, form] = entry;
        tables.hits.add(address_of(form), shape.instance.frame);
        auto instance = shape.instance;
        instance.first = static_cast<std::uint32_t>(parts.size());
        instances.push_back(instance);
        std::ranges::for_each(form->sections, [&](const Section& section) {
            const auto& surface = shape.surfaces[section.surface];
            const bool affects_hit = surface->is_raised() || surface->varies(material_property_geometry_opacity) || surface->texel.surface.opacity < 1.0F;
            const auto sampled = [&] {
                const auto& source = *surface->source;
                const auto& owner = source.owner;
                tables.samples[surface].push_back({.slot = static_cast<std::uint32_t>(parts.size()), .object = owner.object, .instance = owner.instance, .face = owner.face});
                return packed_float3{source.domain.placement.origin.x, source.domain.placement.origin.y, source.spatial ? -1.0F : 1.0F};
            };
            const auto& corner = corners->emplace_back(surface->forms() ? sampled() : packed_float3{});
            tables.hits.add(section.surface, affects_hit ? address_of(surface) : std::uintptr_t{}, corner);
            parts.push_back(part_of(shape, section));
            indirect.insert_range(filled(surface->rows));
            indirect.insert_range(filled(surface->ranges));
        });
        indirect.insert_range(form->reached);
        tables.inputs.insert_range(filled(form->positions));
        std::ranges::for_each(shape.surfaces, retain);
    };
    const auto stored = [&] {
        instances.reserve(placed.size());
        parts.reserve(count);
        corners->reserve(count);
        std::ranges::for_each(std::views::zip(placed, forms), append);
        std::erase_if(tables.inputs, [&](id<MTLTexture> image) { return indirect.contains(image); });
        const bool stays = prior && prior->hits == tables.hits;
        tables.corners = stays ? prior->corners : corners;
        const auto distinct = std::views::keys(tables.samples);
        tables.spatial = std::ranges::any_of(distinct, [](const auto& surface) static { return surface->source->spatial; });
        tables.mask = tables.spatial ? wanted_rows : std::ranges::fold_left(distinct | std::views::transform(&Surface_rows::row_mask), std::uint64_t{}, std::bit_or{});
        const bool plane = placed.size() == 1U && placed.front().grid.form == material_form_plane;
        Storing storing{.memory = library.queue->memory()};
        const id<MTLBuffer> poses = storing.copy(instances);
        const id<MTLBuffer> table = storing.copy(parts);
        const id<MTLBuffer> starts = storing.copy(*tables.corners);
        const material_tables bindings{
            .instances = poses.gpuAddress, .parts = table.gpuAddress, .corners = starts.gpuAddress, .faces = plane ? static_cast<std::uint32_t>(forms.front()->sections.front().triangles) : 0U
        };
        tables.record = storing.copy(std::array{bindings});
        return std::move(storing.outcome).transform([&] {
            const std::array uploaded{poses, table, starts};
            tables.reached.reserve(indirect.size() + uploaded.size());
            tables.reached.append_range(indirect);
            tables.reached.append_range(uploaded);
            tables.forms = std::move(forms);
            return std::move(tables);
        });
    };
    return valid({{.holds = placed.size() == forms.size(), .reason = "the scene needs one pose per form"},
                     {.holds = count != 0U && std::in_range<std::uint32_t>(count) && count <= library.device().maxBufferLength / sizeof(material_part),
                         .reason = "the scene needs parts that fit the device and its 32-bit slots"}})
        .and_then(stored);
}

// --- [REQUIREMENTS]

auto accepted(const Library& library, const material_shape& shape, const Affine& frame, const std::string& place) -> std::expected<void, Failure> {
    const auto ruled = [&](bool holds, std::string_view reason) { return Rule{.holds = holds, .reason = reason, .control = place}; };
    const auto length = library.device().maxBufferLength;
    const auto relieved = [&] {
        const auto side = std::size_t{std::saturating_add(shape.cells, 1U)};
        const bool shown = shape.form != material_form_positions || accepts(library, shape.positions, MTLTextureUsageShaderRead);
        return valid(
            {ruled(is_finite(shape.origin), "needs a finite origin"),
                ruled(shape.thickness >= 0.0F && std::isfinite(shape.thickness), "needs a finite thickness of 0 or more"),
                ruled(std::saturating_mul(side, side) <= UINT32_MAX / (2U * triangle_corners), "takes more cells than 32-bit corners can name"),
                ruled(shape.form != material_form_cube || (shape.rounding >= 0.0F && shape.rounding <= 1.0F), "is a cube, whose rounding lies from 0 to 1"),
                ruled(shown, "takes its form from positions and needs a readable texture of them on this device")});
    };
    const auto triangulated = [&] {
        const auto mesh = shape.mesh != nullptr ? *shape.mesh : mesh_body{};
        const bool points = mesh.positions != nullptr && mesh.vertex_count != 0U && mesh.vertex_count <= length / sizeof(packed_float3);
        const bool faces = mesh.triangles != nullptr && mesh.triangle_count != 0U && mesh.triangle_count <= UINT32_MAX / triangle_corners
                           && mesh.triangle_count <= length / (triangle_corners * sizeof(material_vertex));
        const auto inside = [&](std::uint32_t corner) { return corner < mesh.vertex_count; };
        const auto counted = [&](std::uint32_t part) { return part <= std::numeric_limits<std::uint32_t>::max() - shape.object; };
        return valid({ruled(points && faces, "needs mesh positions and triangles that fit the device and its 32-bit corner indices")}).and_then([&] {
            const auto corners = triangle_corners * mesh.triangle_count;
            return valid(
                {ruled(std::ranges::all_of(borrowed(mesh.triangles, corners), inside), "has a triangle past its positions"),
                    ruled(std::ranges::all_of(borrowed(mesh.positions, mesh.vertex_count), is_finite), "needs finite mesh positions"),
                    ruled(std::ranges::all_of(borrowed(mesh.normals, corners), is_finite), "needs finite corner normals"),
                    ruled(std::ranges::all_of(borrowed(mesh.coordinates, corners), is_finite), "needs finite texture coordinates"),
                    ruled(std::ranges::all_of(borrowed(mesh.parts, mesh.triangle_count), counted), "names a part whose number runs past 32 bits with that of its object")});
        });
    };
    const auto grown = [&] {
        const bool points =
            shape.points != nullptr && shape.point_count >= strand_controls && std::in_range<std::uint32_t>(shape.point_count) && shape.point_count <= length / sizeof(material_strand_point);
        const bool segments = shape.segments != nullptr && shape.segment_count != 0U && std::in_range<std::uint32_t>(shape.segment_count) && shape.segment_count <= length / sizeof(std::uint32_t);
        const auto inside = [&](std::uint32_t first) { return first <= shape.point_count - strand_controls; };
        const auto control = [&](const material_strand_point& point) { return is_finite(point.position) && is_finite(point.place) && std::isfinite(point.radius) && point.radius >= 0.0F; };
        return valid({ruled(points && segments, "needs four or more strand points and a segment that fit the device and its 32-bit indices")}).and_then([&] {
            return valid(
                {ruled(std::ranges::all_of(borrowed(shape.segments, shape.segment_count), inside), "has a segment that reaches past its points"),
                    ruled(std::ranges::all_of(borrowed(shape.points, shape.point_count), control), "needs finite strand positions and coordinates with nonnegative finite radii")});
        });
    };
    const auto volume = simd_determinant(frame.axes);
    const auto usable_axis = [](simd_float3 axis) static {
        const auto squared = simd_length_squared(axis);
        return squared > 0.0F && std::isfinite(squared);
    };
    const bool stands = volume != 0.0F && std::isfinite(volume) && std::isfinite(simd_length_squared(frame.origin)) && std::ranges::all_of(frame.axes.columns, usable_axis);
    return valid({ruled(shape.form <= material_form_strands, "names no form"),
                     ruled(shape.surfaces != nullptr && shape.surface_count != 0U && std::in_range<std::uint32_t>(shape.surface_count), "needs one or more surfaces with 32-bit slots"),
                     ruled(unset(shape.size) || positive(shape.size), "needs a finite positive size, or none"),
                     ruled(shape.cut <= most_cuts, "names a cut past the 15 a picture tells apart"),
                     ruled(stands, "stands at no finite place")})
        .and_then([&] {
            const auto numbered = [](const material_surface& surface) static { return surface.identity <= most_materials; };
            return valid({ruled(std::ranges::all_of(borrowed(shape.surfaces, shape.surface_count), numbered), "numbers a material past the 28 bits a picture holds")});
        })
        .and_then([&] { return by_form(shape.form, relieved, triangulated, grown); });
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

auto with_rays(Shapes shapes, std::span<const material_shape> stated, std::optional<const Tables&> prior = std::nullopt) -> std::expected<std::shared_ptr<const Shapes>, Failure> {
    const auto library = shapes.library;
    const auto device = library->device();
    const auto memory = library->queue->memory();
    const auto built = shapes.earlier.size();
    std::vector<Pending_form> pending{};
    std::multimap<std::uint64_t, std::size_t> known{};
    std::ranges::for_each(std::views::indices(built), [&](std::size_t at) { known.emplace(shapes.earlier[at]->key.topology.digest(), at); });
    const auto form_at = [&](std::size_t at) -> const Form& { return at < built ? *shapes.earlier[at] : pending[at - built].form; };
    const auto planned = [&](const auto& entry) -> std::expected<std::size_t, Failure> {
        const auto& [index, shape, lent] = entry;
        const auto digest = shape.key.topology.digest();
        const auto [first, last] = known.equal_range(digest);
        const auto fitting =
            std::ranges::subrange{first, last} | std::views::values | std::views::filter([&](std::size_t at) { return same_topology(form_at(at), lent, shape); }) | std::ranges::to<std::vector>();
        const auto whole = std::ranges::find_if(fitting, [&](std::size_t at) { return form_at(at).key.relief == shape.key.relief; });
        const auto formed = [&] {
            const auto source = std::ranges::find_if(fitting, [&](std::size_t at) { return at < built; });
            return pend(*library, lent, shape, source != fitting.end() ? shapes.earlier[*source] : nullptr)
                .transform_error(placed_at(std::format("shapes[{}]", index)))
                .transform([&](Pending_form made) {
                    pending.push_back(std::move(made));
                    return known.emplace(digest, built + pending.size() - 1U)->second;
                });
        };
        return whole != fitting.end() ? std::expected<std::size_t, Failure>{*whole} : formed();
    };
    const auto instanced = [&](const std::vector<std::size_t>& chosen) {
        auto every = std::move(shapes.earlier);
        every.append_range(pending | std::views::transform([](Pending_form& made) static { return std::make_shared<const Form>(std::move(made.form)); }));
        const auto forms = chosen | std::views::transform([&](std::size_t at) { return every[at]; }) | std::ranges::to<std::vector>();
        Rays rays{};
        std::set<id<MTLAccelerationStructure>> structures{};
        std::vector<MTLIndirectAccelerationStructureInstanceDescriptor> descriptors{};
        std::ranges::for_each(std::views::zip(shapes.placed, forms), [&](const auto& entry) {
            const auto& [shape, form] = entry;
            descriptors.push_back(
                {.transformationMatrix = std::bit_cast<MTLPackedFloat4x3>(shape.instance.frame),
                    .options = MTLAccelerationStructureInstanceOptionNone,
                    .mask = std::numeric_limits<std::uint8_t>::max(),
                    .intersectionFunctionTableOffset = 0U,
                    .userID = 0U,
                    .accelerationStructureID = form->structure.gpuResourceID});
            structures.insert(form->structure);
        });
        rays.reached.append_range(structures);
        const auto standing = [&](id<MTLBuffer> table) {
            MTL4InstanceAccelerationStructureDescriptor* const descriptor = [MTL4InstanceAccelerationStructureDescriptor new];
            descriptor.instanceDescriptorBuffer = MTL4BufferRange{table.gpuAddress, std::span{descriptors}.size_bytes()};
            descriptor.instanceCount = descriptors.size();
            descriptor.instanceDescriptorStride = sizeof(MTLIndirectAccelerationStructureInstanceDescriptor);
            descriptor.instanceDescriptorType = MTLAccelerationStructureInstanceDescriptorTypeIndirect;
            const auto length = [device accelerationStructureSizesWithDescriptor:descriptor].buildScratchBufferSize;
            return structure_of(*library, descriptor).and_then([&](id<MTLAccelerationStructure> structure) {
                return buffer(memory, length).and_then([&](id<MTLBuffer> scratch) {
                    auto read = rays.reached;
                    read.push_back(table);
                    return library->queue->submit([&](Schedule& schedule) { return schedule.run(structure_built(structure, descriptor, scratch, std::move(read))); }).transform([&] {
                        rays.instances = structure;
                    });
                });
            });
        };
        return buffer(memory, std::as_bytes(std::span{descriptors})).and_then(standing).and_then([&] { return make_tables(*library, shapes.placed, forms, prior); }).transform([&](Tables tables) {
            const auto bounded = std::views::zip_transform([](const Placed_shape& shape, const auto& form) static { return placed_bounds(form->bounds, shape.instance.frame); }, shapes.placed, forms);
            shapes.bounds = std::ranges::fold_left(bounded, nowhere, joined);
            rays.reached.append_range(tables.reached);
            rays.tables = std::move(tables);
            shapes.rays = std::make_shared<const Rays>(std::move(rays));
            shapes.earlier.clear();
            return std::make_shared<const Shapes>(std::move(shapes));
        });
    };
    return valid({{.holds = traces_rays(device), .cause = Cause::unsupported, .reason = "this device draws one plane alone, as it has no intersection function buffers"}})
        .and_then([&] { return traverse(std::views::zip(std::views::indices(stated.size()), shapes.placed, stated), planned); })
        .and_then(
            [&](const std::vector<std::size_t>& chosen) { return (pending.empty() ? std::expected<void, Failure>{} : build_forms(*library, pending)).and_then([&] { return instanced(chosen); }); });
}

auto formed_shapes(const Library& library, std::span<const material_shape> stated, const std::shared_ptr<const Shapes>& held, std::vector<Held_bake>& bakes, const Progress& progress)
    -> std::expected<std::shared_ptr<const Shapes>, Failure> {
    const auto former = borrowed(held.get());
    const auto prior = former.transform([](const Shapes& before [[clang::lifetimebound]]) static -> const Tables& { return before.tables(); });
    const auto edit = former.transform([](const Shapes& before) static { return before.edit + 1U; }).value_or(1U);
    const auto standing = former.transform([](const Shapes& before) static { return std::span<const Placed_shape>{before.placed}; }).value_or(std::span<const Placed_shape>{});

    struct Object {
        std::vector<std::size_t> earlier;
        std::size_t count{};
    };

    std::map<std::uint32_t, Object> objects{};
    std::ranges::for_each(std::views::indices(standing.size()), [&](std::size_t at) { objects[standing[at].instance.object].earlier.push_back(at); });
    std::multimap<std::uint64_t, std::shared_ptr<const Surface_rows>> known{};
    std::ranges::for_each(
        standing | std::views::transform(&Placed_shape::surfaces) | std::views::join | std::ranges::to<std::set>(), [&](const auto& rows) { known.emplace(rows->key->digest(), rows); });
    const auto placed = [&](std::size_t index) {
        const auto& shape = stated[index];
        auto& object = objects[shape.object];
        const auto ordinal = object.count++;
        const auto before = data::outcomes::at(std::span{object.earlier}, ordinal);
        const auto last = before.transform([&](std::size_t at) -> const Placed_shape& { return standing[at]; });
        const auto frame = frame_of(shape);
        const auto place = std::format("shapes[{}]", index);
        const auto formed = [&] {
            const auto surfaces = borrowed(shape.surfaces, shape.surface_count);
            const auto mapping = mapping_of(shape, surfaces);
            const auto surface_at = [&](std::size_t slot) {
                const auto& surface = surfaces[slot];
                const auto [extent, repeats] = mapping(surface);
                const auto formerly = last.and_then([&](const Placed_shape& stood) { return data::outcomes::at(std::span{stood.surfaces}, slot); });
                const bool changed = surface.program != nullptr && formerly.transform([](const auto& rows) static { return rows->program != nullptr; }).value_or(false);
                const auto held_at = changed ? std::optional{Bake_place{.object = shape.object, .ordinal = ordinal, .slot = slot}} : std::nullopt;
                return form_surface(library, shape, surface, slot, extent, repeats, held_at, known, bakes, progress).transform_error(placed_at(std::format("{}.surfaces[{}]", place, slot)));
            };
            const auto standing_at = [&](std::vector<std::shared_ptr<const Surface_rows>> rows) -> Placed_shape {
                const auto grid = shape.form == material_form_mesh || shape.form == material_form_strands ? material_grid{.form = shape.form} : grid_of(shape, *rows.front());
                const auto pose = described(frame);
                Placed_shape made{
                    .surfaces = std::move(rows),
                    .materials = surfaces | std::views::transform(&material_surface::identity) | std::ranges::to<std::vector>(),
                    .grid = grid,
                    .fiber = shape.fiber,
                    .instance = {.frame = pose, .previous = pose, .object = shape.object, .cut = shape.cut, .changed = edit, .outward = std::copysign(1.0F, simd_determinant(frame.axes))}
                };
                made.key = form_key(shape, made);
                std::ranges::for_each(before, [&](std::size_t at) {
                    const auto& [stood, form] = std::tie(standing[at], *prior->forms[at]);
                    const bool stays = std::ranges::equal(bytes(stood.instance.frame), bytes(pose));
                    const bool same = stood.surfaces == made.surfaces && stood.materials == made.materials && stood.key.relief == made.key.relief && same_topology(form, shape, made);
                    made.instance.previous = stays ? stood.instance.previous : stood.instance.frame;
                    made.instance.moved = stays ? stood.instance.moved : edit;
                    made.instance.changed = same ? stood.instance.changed : edit;
                });
                return made;
            };
            return traverse(std::views::indices(surfaces.size()), surface_at).transform(standing_at);
        };
        return accepted(library, shape, frame, place).and_then(formed);
    };
    const auto assembled = [&](std::vector<Placed_shape> shapes) -> std::expected<std::shared_ptr<const Shapes>, Failure> {
        const bool flat = shapes.size() == 1U && shapes.front().grid.form == material_form_plane;
        const auto usable = [](const Shapes& before) static { return before.rays ? before.rays->tables.forms | std::ranges::to<std::set>() | std::ranges::to<std::vector>() : before.earlier; };
        Shapes made{
            .library = library.shared_from_this(),
            .scatters = std::ranges::any_of(shapes | std::views::transform(&Placed_shape::surfaces) | std::views::join, &Surface_rows::scatters),
            .placed = std::move(shapes),
            .edit = edit,
            .earlier = former.transform(usable).value_or(std::vector<std::shared_ptr<const Form>>{})
        };
        const auto level = [&] {
            const auto& plane = made.placed.front();
            const auto drawn = former.and_then([](const Shapes& before [[clang::lifetimebound]]) static { return borrowed(before.plane ? &before.plane->forms.front() : nullptr); });
            const auto stands = drawn.and_then([&](const std::shared_ptr<const Form>& form) { return form->key == plane.key ? std::optional{form} : std::nullopt; });
            const auto formed = [&] {
                return pend_plane(library, plane).transform([&](Pending_form pending) {
                    pending.form.key = plane.key;
                    return std::make_shared<const Form>(outlined(std::move(pending.form), plane.heights()));
                });
            };
            return (stands ? std::expected<std::shared_ptr<const Form>, Failure>{*stands} : formed()).and_then([&](const std::shared_ptr<const Form>& form) {
                return make_tables(library, made.placed, {form}, prior).transform([&](Tables tables) {
                    made.bounds = placed_bounds(form->bounds, plane.instance.frame);
                    made.plane = std::move(tables);
                    return std::make_shared<const Shapes>(std::move(made));
                });
            });
        };
        return flat ? level() : with_rays(std::move(made), stated, prior);
    };
    const auto stands = [](const Placed_shape& before, const Placed_shape& now) static {
        const auto told = [](const Placed_shape& shape) static {
            return Value_key{Value_key{}.add(shape.fiber, shape.instance.object, shape.instance.cut, shape.instance.moved, shape.instance.changed)};
        };
        return told(before) == told(now);
    };
    const auto formed = [&] {
        auto shapes = traverse(std::views::indices(stated.size()), placed);
        std::erase_if(bakes, [&](const Held_bake& bake) { return shapes && bake.place.ordinal >= objects[bake.place.object].count; });
        const auto room = static_cast<double>(held_share) * static_cast<double>(library.room());
        const auto prefix = std::ranges::fold_left(bakes, std::pair{0.0, 0UZ}, [&](auto kept, const Held_bake& next) {
            const auto used = kept.first + static_cast<double>(next.bake->work.cost().bytes);
            return std::pair{used, kept.second + std::size_t{kept.second == 0U || used <= room}};
        });
        bakes.resize(prefix.second);
        return std::move(shapes).and_then(
            [&](std::vector<Placed_shape> made) { return std::ranges::equal(standing, made, stands) ? std::expected<std::shared_ptr<const Shapes>, Failure>{held} : assembled(std::move(made)); });
    };
    return valid({{.holds = !stated.empty() && std::in_range<std::uint32_t>(stated.size()) && stated.size() <= library.device().maxBufferLength / sizeof(material_shape_instance),
                     .reason = "a scene needs one or more shapes that fit the device and its 32-bit indices"}})
        .and_then(formed);
}

// --- [LIGHTING]

auto supplied(shading_texture_picture map) -> id<MTLTexture> _Nullable { return (__bridge id<MTLTexture>)std::bit_cast<void*>(static_cast<std::uintptr_t>(map.handle)); }

auto generate_mipmaps(Schedule& schedule, id<MTLTexture> image) -> std::expected<void, Failure> {
    const auto generate = [&] {
        return schedule.run(Command{.touched = {{.resource = image, .written = true}}, .encode = [=](id<MTL4ComputeCommandEncoder> encoder) { [encoder generateMipmapsForTexture:image]; }});
    };
    return image.mipmapLevelCount > 1U ? generate() : std::expected<void, Failure>{};
}

auto leveled(const Library& library, Schedule& schedule, id<MTLTexture> image) -> std::expected<id<MTLTexture>, Failure> {
    const auto longest = static_cast<std::size_t>(std::max(image.width, image.height));
    const auto copied = [&](id<MTLTexture> made) { return schedule.copy(image, made).and_then([&] { return generate_mipmaps(schedule, made); }).transform([&] { return made; }); };
    const auto shape =
        Shape{.format = image.pixelFormat, .extent = MTLSizeMake(image.width, image.height, 1U), .levels = full_levels(longest), .usage = MTLTextureUsageShaderRead | MTLTextureUsageRenderTarget};
    return image.mipmapLevelCount > 1U || longest == 1U ? std::expected<id<MTLTexture>, Failure>{image} : texture(library.queue->memory(), shape).and_then(copied);
}

auto usual_rig(const Library& library) -> Placed_rig {
    return Placed_rig{library.catalog->record("shading_light_rig")
            .transform([](const graphics::materials::Definition& listed) static {
                const void* const held = listed.presets.front().node->record;
                return *static_cast<const shading_light_rig*>(held);
            })
            .value_or(shading_light_rig{.room = shading_light_studio_photographic})};
}

auto rig_key(const material_light_sources& rig) -> Value_key {
    Value_key key{};
    key.add(id<MTLTexture>{rig.panorama}, id<MTLTexture>{rig.radiance}, rig.backdrop, rig.turn, rig.gain, rig.sun, rig.size, rig.side, rig.filtered_side);
    key.add(borrowed(rig.masks), borrowed(rig.emitters), std::size_t{rig.lights.count});
    std::ranges::for_each(borrowed(rig.lights), [&](shading_light light) {
        light.reserved = 0U;
        key.add(light);
    });
    key.add(rig.reflection.enabled, rig.background.enabled);
    const auto enabled = [](const material_surroundings& scene) static { return scene.enabled != 0U; };
    std::ranges::for_each(std::array{std::cref(rig.reflection), std::cref(rig.background)} | std::views::filter(enabled),
        [&](const material_surroundings& scene) { key.add(id<MTLTexture>{scene.panorama}, id<MTLTexture>{scene.radiance}, scene.backdrop, scene.turn, scene.gain); });
    return key;
}

auto accepted(const Library& library, const material_light_sources& rig) -> std::expected<void, Failure> {
    const auto largest = std::bit_floor(longest_side(library));
    const auto sun = static_cast<std::uint32_t>(rig.panorama != nil);
    const auto most = std::to_underlying(shading_most_lamps) - sun;
    const auto limited = [](std::uint32_t length) static { return std::format("takes a list of up to {}", length); };
    const auto supplied_list = [](const auto& list) static { return list.count == 0U || list.first != nullptr; };
    const auto powered = std::format("takes a power of 2 up to {}", largest);
    const auto spectral = std::format("names a spectrum past the {} of the rig", rig.emitters.count);
    const auto readable = [&](id<MTLTexture> _Nullable image, std::string_view control) {
        return Rule{.holds = image == nil || accepts(library, image, MTLTextureUsageShaderRead), .reason = "must be a readable texture on the device of the library", .control = control};
    };
    const auto sided = [&](std::uint32_t side, std::uint32_t least) { return std::has_single_bit(side) && side >= least && side <= largest; };
    const auto lit = [&](const auto& entry) {
        const auto& [index, light] = entry;
        const auto place = std::format("lights[{}]", index);
        return valid(
            {readable(supplied(light.picture), place + ".picture"),
                readable(supplied(light.profile), place + ".profile"),
                {.holds = light.masks == 0U && light.mask_count == 0U, .reason = "masks belong to the whole rig", .control = place + ".masks"},
                {.holds = light.emitter <= rig.emitters.count, .reason = spectral, .control = place + ".emitter"}});
    };
    const auto pictured = [&](const auto& entry) {
        const auto& [index, mask] = entry;
        return valid({readable(supplied(mask.picture), std::format("masks[{}].picture", index))});
    };
    const auto side = rig.radiance != nil ? static_cast<std::uint32_t>(rig.radiance.width) : rig.side;
    return valid({{.holds = sided(side, 1U), .reason = powered, .control = "side"},
                     {.holds = sided(rig.filtered_side, 1U << filtered_levels), .reason = powered, .control = "filtered_side"},
                     {.holds = supplied_list(rig.lights) && rig.lights.count <= most, .reason = limited(most), .control = "lights"},
                     {.holds = supplied_list(rig.masks) && rig.masks.count <= shading_light_most_masks, .reason = limited(std::to_underlying(shading_light_most_masks)), .control = "masks"},
                     {.holds = supplied_list(rig.emitters), .reason = "counts spectra and gives none", .control = "emitters"},
                     {.holds = Lamps::length(std::size_t{rig.lights.count} + sun, rig.emitters.count) <= library.device().maxBufferLength,
                         .reason = "the lights and their spectra exceed the device's buffer length",
                         .control = "emitters"},
                     {.holds = rig.size >= 0.0F && std::isfinite(rig.size), .reason = "takes a finite length, or 0 for that of the scene", .control = "size"},
                     {.holds = rig.sun >= 0.0F && std::isfinite(rig.sun), .reason = "takes a finite factor, or 0 for that of a clear sky", .control = "sun"},
                     readable(rig.panorama, "panorama"),
                     readable(rig.radiance, "radiance"),
                     {.holds = filled(rig.radiance).transform([&](id<MTLTexture> map) { return map.height == side && map.mipmapLevelCount == full_levels(side); }).value_or(true),
                         .reason = "takes a square map with every level",
                         .control = "radiance"}})
        .and_then([&] { return each(std::views::enumerate(borrowed(rig.lights)), lit); })
        .and_then([&] { return each(std::views::enumerate(borrowed(rig.masks)), pictured); });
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
    const auto irradiance = summed(within, [&](std::size_t at) { return simd_float3{weight(at) * simd_max(unpacked(rings[at].radiance) - unpacked(around.radiance), simd_float3(0.0F))}; });
    const auto light = summed(within, [&](std::size_t at) { return weight(at) * std::max(rings[at].brightness - around.brightness, 0.0F); });
    const auto lean = summed(within, [&](std::size_t at) { return simd_float3{weight(at) * std::sin(ring(at)) * unpacked(rings[at].lean)}; });
    const auto toward = simd_normalize(unpacked(rings.front().toward) + lean / std::max(light, std::numeric_limits<float>::min()));
    const auto height = std::asin(std::clamp(toward.z, -1.0F, 1.0F));
    const auto rivals = [&](const material_sky_cell& at) { return at.toward.z > 0.0F && simd_dot(unpacked(at.toward), toward) < std::cos(sun_apart) && at.brightest > whole_share * peak; };
    const auto alone = [&] { return std::ranges::none_of(cells, rivals); };
    const auto clear = [&] {
        const auto open = [&](const material_sky_cell& at) { return std::abs(std::asin(std::clamp(at.toward.z, -1.0F, 1.0F)) - height) > sun_apart; };
        const auto sky = std::ranges::fold_left(
            cells | std::views::filter(open), simd_float2(0.0F), [](simd_float2 sum, const material_sky_cell& at) static { return simd_float2{sum + simd_float2{at.level, at.share}}; });
        const auto day = shading_light_daylight_read(&shading_light_daylight_measured, height, shading_light_sky_clear.haze, shading_light_sky_clear.altitude);
        return simd_float3{unpacked(day.sun) * (sky.x / std::max(sky.y, std::numeric_limits<float>::min()) / shading_luminance(day.sky))};
    };
    const auto found = [&] {
        return Panorama_sun{
            .toward = toward,
            .irradiance = irradiance,
            .clear = clear(),
            .radius = std::max(radius, sun_radius),
            .patch = {.toward = packed(toward), .radius = ring_breadth * static_cast<float>(cut), .radiance = around.radiance}
        };
    };
    return toward.z > 0.0F && radius <= widest_sun && peak > sun_contrast * around.brightness && alone() ? std::optional{found()} : std::nullopt;
}

auto sun_lamp(const Panorama_sun& sun, const material_light_sources& rig) -> shading_light {
    const auto toward = simd_act(simd_inverse(rotation_of(rig.turn)), sun.toward);
    const auto radius = rig.sun > 0.0F ? sun.radius : sun_radius;
    const auto light = simd_float3{rig.sun > 0.0F ? rig.sun * unpacked(rig.gain) * sun.irradiance : shading_transformed(shading_color_gamut_rec709.to_xyz, rig.gain).y * sun.clear};
    return shading_light_facing(shading_light_shape_distant, packed(toward), radius, packed(light));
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
            .image = ready, .sun = sun_in(borrowed(static_cast<const material_sky_cell*>(cells.contents), count), borrowed(static_cast<const material_sun_ring*>(rings.contents), material_sun_rings))
        };
    });
}

auto surround(const Library& library, const material_light_sources& rig, Surrounding_maps maps, bool extract_sun) -> std::expected<Surrounding_maps, Failure> {
    const shading_light_environment measured{.radiance = {handle_of(maps.radiance)}, .filtered = {handle_of(maps.filtered)}, .gain = {.x = 1.0F, .y = 1.0F, .z = 1.0F}};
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
            const auto project = [&] {
                return schedule
                    .run(Pass{
                        .kernel = {.name = "material_environment_map"},
                        .grid = square(rig.side),
                        .textures = {levels_of(maps.radiance, 0U), panorama.image},
                        .arguments = {{.slot = 0U, .value = bytes(rig.backdrop)}, {.slot = 1U, .value = bytes(patch)}}
                    })
                    .and_then([&] { return generate_mipmaps(schedule, maps.radiance); });
            };
            return (rig.radiance != nullptr ? std::expected<void, Failure>{} : project()).and_then([&] {
                return each(std::views::indices(filtered_levels), [&](std::size_t level) { return softened(schedule, level); });
            });
        });
    };
    const auto read = filled(maps.panorama).transform([&](id<MTLTexture> image) { return extract_sun ? read_panorama(library, image) : std::expected<Panorama, Failure>{Panorama{.image = image}}; });
    return read.value_or(std::expected<Panorama, Failure>{}).and_then(mapped).transform([&] { return maps; });
}

auto maps_of(const Library& library, material_light_sources rig, const std::optional<Surrounding_maps>& former, bool extract_sun) -> std::expected<Surrounding_maps, Failure> {
    const auto radiance = filled(rig.radiance);
    rig.side = radiance ? static_cast<std::uint32_t>((*radiance).width) : rig.side;
    const Value_key surroundings{Value_key{}.add(id<MTLTexture>{rig.panorama}, id<MTLTexture>{rig.radiance}, rig.backdrop, rig.side, rig.filtered_side)};
    const auto opened = [&] {
        Storing storing{.memory = library.queue->memory()};
        const auto map = [&](std::uint32_t side, std::size_t levels) { return storing.image({.format = MTLPixelFormatRGBA32Float, .extent = square(side), .levels = levels}); };
        const Surrounding_maps maps{
            .key = surroundings, .panorama = rig.panorama, .radiance = radiance ? *radiance : map(rig.side, full_levels(rig.side)), .filtered = map(rig.filtered_side, filtered_levels)
        };
        return std::move(storing.outcome).and_then([&] { return surround(library, rig, maps, extract_sun); });
    };
    return former && former->key == surroundings ? std::expected<Surrounding_maps, Failure>{*former} : opened();
}

auto make_lighting(const Library& library, material_light_sources rig, const std::shared_ptr<const Lighting>& former) -> std::expected<std::shared_ptr<const Lighting>, Failure> {
    const auto selected = [](auto source) static {
        source.panorama = source.radiance == nil ? source.panorama : nil;
        return source;
    };
    const auto shown = [&](const material_surroundings& scene) { return scene.enabled != 0U ? selected(scene) : material_surroundings{}; };
    rig = selected(rig);
    rig.reflection = shown(rig.reflection);
    rig.background = shown(rig.background);
    rig.side = rig.side != 0U ? rig.side : usual_side;
    rig.filtered_side = rig.filtered_side != 0U ? rig.filtered_side : usual_filtered_side;
    const auto alternate = [&](const material_surroundings& scene, std::optional<Surrounding_maps> Lighting::* previous) -> std::expected<std::optional<Surrounding_maps>, Failure> {
        const auto load = [&] {
            const material_light_sources source{.panorama = scene.panorama, .radiance = scene.radiance, .backdrop = scene.backdrop, .side = rig.side, .filtered_side = rig.filtered_side};
            return accepted(library, source).and_then([&] { return maps_of(library, source, former ? (*former).*previous : std::nullopt, false); }).transform([](const Surrounding_maps& maps) static {
                return std::optional{maps};
            });
        };
        return scene.enabled != 0U ? load() : std::expected<std::optional<Surrounding_maps>, Failure>{};
    };
    const auto lit = [&](Value_key key, const Surrounding_maps& maps, const std::optional<Surrounding_maps>& reflection, const std::optional<Surrounding_maps>& background) {
        const auto environment = [](const Surrounding_maps& around, const auto& source) static {
            return shading_light_environment{.radiance = {handle_of(around.radiance)}, .filtered = {handle_of(around.filtered)}, .turn = source.turn, .gain = source.gain};
        };
        const auto lighting = std::make_shared<Lighting>(Lighting{
            .maps = maps,
            .reflection = reflection,
            .background = background,
            .key = std::move(key),
            .lights = borrowed(rig.lights) | std::ranges::to<std::vector>(),
            .sun = maps.sun.transform([&](const Panorama_sun& sun) { return sun_lamp(sun, rig); }),
            .masks = borrowed(rig.masks) | std::ranges::to<std::vector>(),
            .emitters = borrowed(rig.emitters) | std::ranges::to<std::vector>(),
            .sources = borrowed(rig.emitters) | std::views::transform([](const shading_lamp& emitter) static {
                return shading_lamp_source{.emitter = emitter, .rendering = shading_lamp_rendering(emitter)};
            }) | std::ranges::to<std::vector>(),
            .reached = {maps.radiance, maps.filtered},
            .environment = environment(maps, rig),
            .mirrored = reflection ? environment(*reflection, rig.reflection) : shading_light_environment{},
            .distant = background ? environment(*background, rig.background) : shading_light_environment{},
            .rig = rig
        });
        std::ranges::for_each(std::views::concat(reflection, background), [&](const Surrounding_maps& around) {
            lighting->reached.push_back(around.radiance);
            lighting->reached.push_back(around.filtered);
        });
        lighting->rig.lights.first = lighting->lights.data();
        lighting->rig.masks.first = lighting->masks.data();
        lighting->rig.emitters.first = lighting->emitters.data();
        std::set<id<MTLTexture> _Nullable> given{};
        std::ranges::for_each(lighting->lights, [&](const shading_light& light) { given.insert_range(std::array{supplied(light.picture), supplied(light.profile)}); });
        std::ranges::for_each(lighting->masks, [&](const shading_light_mask& mask) { given.insert(supplied(mask.picture)); });
        given.erase(nil);
        const auto encoded = [&](Schedule& schedule) {
            return each(given, [&](id<MTLTexture> image) {
                const auto held = former ? data::outcomes::find(former->leveled, image) : std::nullopt;
                return (held ? std::expected<id<MTLTexture>, Failure>{*held} : leveled(library, schedule, image)).transform([&](id<MTLTexture> ready) {
                    lighting->leveled.emplace(image, ready);
                    lighting->reached.push_back(ready);
                });
            });
        };
        return (given.empty() ? std::expected<void, Failure>{} : library.queue->submit(encoded)).transform([&] { return std::shared_ptr<const Lighting>{lighting}; });
    };
    const auto relit = [&](Value_key key) {
        return maps_of(library, rig, former ? std::optional{former->maps} : std::nullopt, true).and_then([&](const Surrounding_maps& maps) {
            return alternate(rig.reflection, &Lighting::reflection).and_then([&](const std::optional<Surrounding_maps>& reflection) {
                return alternate(rig.background, &Lighting::background).and_then([&](const std::optional<Surrounding_maps>& background) { return lit(std::move(key), maps, reflection, background); });
            });
        });
    };
    return accepted(library, rig).and_then([&] {
        auto key = rig_key(rig);
        return former != nullptr && former->key == key ? std::expected<std::shared_ptr<const Lighting>, Failure>{former} : relit(std::move(key));
    });
}

// --- [CAMERA]

auto usable(const shading_camera_view& view) -> bool {
    const auto volume = simd_determinant(std::bit_cast<simd_float4x4>(view.camera.view_to_world));
    auto lens = view.camera.lens;
    lens.width = std::max(lens.width, 1U);
    lens.height = std::max(lens.height, 1U);
    return std::isfinite(volume) && volume != 0.0F && is_finite(view.jitter) && shading_camera_exists(lens);
}

auto usable(const imaging_lens_focus& focus) -> bool {
    const bool stated =
        focus.focal_length > 0.0F && std::isfinite(focus.focal_length) && focus.distance > 0.0F && std::isfinite(focus.distance) && std::isfinite(focus.curvature) && is_finite(focus.tilt);
    return focus.f_number == 0.0F || (focus.f_number > 0.0F && std::isfinite(focus.f_number) && stated);
}

auto sized(shading_camera_view view, MTLSize size) -> shading_camera_view {
    view.camera.lens.width = static_cast<std::uint32_t>(size.width);
    view.camera.lens.height = static_cast<std::uint32_t>(size.height);
    return view;
}

auto framed(const material_bounds& bounds, const material_view& view, float aspect) -> shading_camera_view {
    constexpr packed_float3 upright{.z = 1.0F};
    const auto given = [=](packed_float3 heading) { return simd_length_squared(unpacked(heading)) > 0.0F ? heading : upright; };
    const auto low = unpacked(bounds.least);
    const auto high = unpacked(bounds.most);
    const auto middle = simd_mix(low, high, simd_float3(0.5F));
    const auto radius = std::max(0.5F * simd_distance(low, high), least_radius);
    const auto toward = simd_normalize(unpacked(given(view.toward)));
    const bool parallel = !(view.distance > 0.0F);
    const auto away = radius * (parallel ? 2.0F : std::max(view.distance, least_distance));
    const auto eye = middle + away * toward;
    auto camera = shading_camera_look_at(packed(eye), packed(middle), given(view.up), {.kind = parallel ? shading_camera_projection_orthographic : shading_camera_projection_rectilinear});
    const auto axis = [&](std::size_t at) {
        const auto& row = std::span{camera.view_to_world.rows}[at];
        return simd_float3{row.x, row.y, row.z};
    };
    const auto reach = [&](std::uint32_t at) {
        const auto offset = corner_of(bounds, at) - eye;
        return std::max(std::abs(simd_dot(offset, axis(0U))) / aspect, std::abs(simd_dot(offset, axis(1U)))) / (parallel ? 1.0F : -simd_dot(offset, toward));
    };
    const auto height = 2.0F * (view.share > 0.0F ? view.share : 1.0F) * std::ranges::max(std::views::indices(8U) | std::views::transform(reach));
    camera.lens.size = {aspect * height, height};
    return {.camera = camera, .depth = parallel ? shading_camera_depth{.scale = -2.0F * away, .offset = 2.0F * away} : shading_camera_depth{.scale = depth_span / away, .reciprocal = 1U}};
}

// --- [LAMPS]

auto lamps_of(const Lighting& lighting, const material_bounds& bounds, const graphics::scheduling::Memory& memory) -> std::expected<Lamps, Failure> {
    const auto low = unpacked(bounds.least);
    const auto high = unpacked(bounds.most);
    const bool stands = lighting.rig.size > 0.0F;
    const auto size = stands ? lighting.rig.size : std::max(simd_reduce_max(high - low), least_radius);
    const auto middle = stands ? simd_float3(0.0F) : simd_mix(low, high, simd_float3(0.5F));
    const auto readied = [&](shading_texture_picture map) { return shading_texture_picture{.handle = data::outcomes::find(lighting.leveled, supplied(map)).transform(handle_of).value_or(0U)}; };
    const auto center = [&](packed_float3 point) { return packed(size * unpacked(point) + middle); };
    const auto placed = [&](auto held, packed_float3 at) {
        held.picture = readied(held.picture);
        held.center = at;
        held.across = packed(size * unpacked(held.across));
        held.up = packed(size * unpacked(held.up));
        return held;
    };
    const auto lights = std::views::concat(lighting.lights, lighting.sun);
    const auto count = lights.size();
    Storing storing{.memory = memory};
    const id<MTLBuffer> _Nullable table = lighting.masks.empty() ? nil : storing.room<shading_light_mask>(lighting.masks.size(), MTLResourceStorageModeShared);
    const id<MTLBuffer> records = storing.room<std::byte>(Lamps::length(count, lighting.sources.size()), MTLResourceStorageModeShared);
    const auto lit = [&](const shading_light& light) {
        auto lamp = placed(light, light.shape == shading_light_shape_distant ? light.center : center(light.center));
        lamp.profile = readied(light.profile);
        lamp.masks = table != nil ? table.gpuAddress : 0U;
        lamp.mask_count = static_cast<std::uint32_t>(lighting.masks.size());
        return lamp;
    };
    return std::move(storing.outcome).transform([&] {
        std::ranges::for_each(filled(table), [&](id<MTLBuffer> held) {
            const auto masks = borrowed(static_cast<shading_light_mask*>(held.contents), lighting.masks.size());
            const auto placed_mask = [&](const shading_light_mask& mask) { return placed(mask, center(mask.center)); };
            std::ranges::uninitialized_copy(lighting.masks | std::views::transform(placed_mask), masks);
        });
        const auto lamps = borrowed(static_cast<shading_light*>(records.contents), std::max(count, 1UZ));
        std::ranges::uninitialized_copy(lights | std::views::transform(lit), lamps);
        std::ranges::uninitialized_value_construct(lamps.subspan(count));
        const auto storage = borrowed(static_cast<std::byte*>(records.contents), records.length);
        std::ranges::copy(std::as_bytes(std::span{lighting.sources}), storage.subspan(lamps.size_bytes()).begin());
        return Lamps{.records = records, .count = static_cast<std::uint32_t>(count), .masks = table};
    });
}

// --- [PASSES]

auto planes_of(const std::same_as<material_picture> auto& picture) {
    const auto& [... planes, _] = picture;
    return std::array<id<MTLTexture> _Nullable, sizeof...(planes)>{planes...};
}

auto takes_rays(const Shapes& shapes, material_method method) -> bool {
    const auto& first = shapes.placed.front();
    return !shapes.plane || (method != material_method_shaded && method != material_method_formed && !first.surfaces.front()->is_opaque(is_sheet(first.grid)));
}

auto openings_of(const Library& library, const Rays& rays, material_method method, const Progress& progress) -> std::expected<Pass, Failure> {
    const auto& queue = *library.queue;
    Kernel kernel{.name = method == material_method_traced ? "material_traced" : "material_shaded", .reachable = {"material_opening", "material_relief_opening"}};
    const auto linked = [&](id<MTLComputePipelineState> pipeline) {
        return traverse(kernel.reachable, [&](const std::string& name) -> std::expected<MTLResourceID, Failure> {
            const auto entry = filled(@(name.c_str()))
                                   .transform([&](NSString* symbol) {
                                       const id<MTLFunctionHandle> _Nullable function = [pipeline functionHandleWithName:symbol];
                                       return function != nil && function.functionType == MTLFunctionTypeIntersection ? function.gpuResourceID : MTLResourceID{};
                                   })
                                   .value_or(MTLResourceID{});
            return std::bit_cast<std::uint64_t>(entry) != 0U ? std::expected<MTLResourceID, Failure>{entry}
                                                             : failure(Cause::unsupported, std::format("{} has no intersection function for {}", kernel.name, name));
        });
    };
    const auto bound = [&](const std::vector<MTLResourceID>& handles) {
        const auto entries = std::as_bytes(std::span{handles});
        return buffer(queue.memory(), entries).transform([&](id<MTLBuffer> openings) {
            const MTLIntersectionFunctionBufferArguments functions{
                .intersectionFunctionBuffer = openings.gpuAddress, .intersectionFunctionBufferSize = entries.size(), .intersectionFunctionStride = sizeof(MTLResourceID)
            };
            return Pass{
                .kernel = std::move(kernel),
                .arguments = {{.slot = material_slot_instances, .value = rays.instances}, {.slot = material_slot_openings, .value = bytes(functions)}},
                .reached = {openings}
            };
        });
    };
    return queue.prepare(std::span{&kernel, 1UZ}, borrowed(progress.cancelled)).and_then([&] { return queue.pipeline(kernel); }).and_then(linked).and_then(bound);
}

template <material_method Method>
auto scene_pass(const Drawing& drawing, material_method shot = Method) -> Pass {
    const auto& shapes = *drawing.shapes;
    const bool linked = takes_rays(shapes, shot);
    const auto& tables = linked ? shapes.rays->tables : *shapes.plane;
    auto pass =
        linked ? *(Method == material_method_traced ? drawing.traced : drawing.shaded) : Pass{.kernel = {.name = Method == material_method_traced ? "material_traced_plane" : "material_shaded_plane"}};
    pass.arguments.push_back({.slot = material_slot_tables, .value = Range{.buffer = tables.record}});
    pass.arguments.push_back({.slot = material_slot_lights, .value = Range{.buffer = drawing.lamps.records}});
    pass.reached.append_range(std::views::concat(linked ? shapes.rays->reached : tables.reached, drawing.lighting->reached, filled<id<MTLAllocation>>(drawing.lamps.masks)));
    return pass;
}

auto gathered(Schedule& schedule, Pass pass, material_path_view view, std::uint32_t samples, std::size_t rounds, const Progress& progress, std::optional<std::uint64_t> workload = {})
    -> std::expected<std::uint32_t, Failure> {
    const auto first = view.frame;
    const auto height = std::size_t{view.view.camera.lens.height};
    const auto rows = std::size_t{pass.grid.height};
    const auto strips = (height + rows - 1U) / rows;
    view.rounds = static_cast<std::uint32_t>(rounds);
    auto& record = pass.arguments.emplace_back(material_slot_view).value.emplace<std::vector<std::byte>>();
    return data::outcomes::iterate(0U, [&](std::uint32_t done) -> std::expected<std::optional<std::uint32_t>, Failure> {
        const bool ends = done == samples || stopped(borrowed(progress.cancelled));
        view.frame = first + done;
        const auto draw = [&](std::size_t step) {
            const auto row = step / rounds * rows;
            view.row = static_cast<std::uint32_t>(row);
            view.round = static_cast<std::uint32_t>(step % rounds);
            pass.grid.height = std::min(rows, height - row);
            pass.origin.height = row;
            pass.workload = workload.transform([&](auto key) { return digest_of(key, view.round).value(); }).value_or(0U);
            record.assign_range(std::as_bytes(std::span{&view, 1UZ}));
            return schedule.run(std::span<const Pass>{&pass, 1UZ});
        };
        return ends ? std::expected<std::optional<std::uint32_t>, Failure>{std::nullopt} : each(std::views::indices(strips * rounds), draw).transform([&] { return std::optional{done + 1U}; });
    });
}

auto shade(const Drawing& drawing,
    Schedule& schedule,
    const material_path_view& first,
    material_method method,
    std::vector<id<MTLTexture> _Nullable> planes,
    std::uint32_t samples = 1U,
    const Progress& progress = {}) -> std::expected<std::uint32_t, Failure> {
    const auto rounds = first.shading == material_shading_light ? std::max((first.light_count + material_shaded_lamps - 1U) / material_shaded_lamps, 1U) : 1U;
    const auto& lens = first.view.camera.lens;
    auto pass = scene_pass<material_method_shaded>(drawing, method);
    pass.grid = MTLSizeMake(lens.width, lens.height, 1U);
    pass.textures = std::move(planes);
    return gathered(schedule, std::move(pass), first, samples, rounds, progress);
}

auto trace(Drawing& drawing, Schedule& schedule, const material_path_view& first, std::uint32_t samples, std::vector<id<MTLTexture> _Nullable> planes, const Progress& progress = {})
    -> std::expected<std::uint32_t, Failure> {
    const auto& library = *drawing.shapes->library;
    const auto& lens = first.view.camera.lens;
    const auto available = std::max<std::uint64_t>(library.room(), drawing.paths.length);
    const auto capacity = std::min<std::uint64_t>(available, library.device().maxBufferLength) / sizeof(material_path);
    const auto full = static_cast<std::size_t>(std::min<std::uint64_t>(capacity, material_stored_paths)) / lens.width;
    const auto surfaces = std::size_t{first.bounces} + 2U;
    const auto steps = drawing.shapes->scatters ? 2U * surfaces + first.scatterings : surfaces;
    const auto rounds = (steps + material_path_steps - 1U) / material_path_steps;
    const auto height = std::size_t{lens.height};
    const auto rows = rounds == 1U ? height : std::min(height, full >= material_path_side ? full / material_path_side * material_path_side : std::max(full, 1UZ));
    const auto length = sizeof(material_path) * (rounds > 1U ? lens.width * rows : 1U);
    const auto workload = digest_of(drawing.shapes.get(), drawing.shapes->edit, drawing.lighting.get(), first.view, first.focus, first.centered, first.bounces, first.scatterings);
    const auto stored = drawing.paths.length >= length ? std::expected<id<MTLBuffer>, Failure>{drawing.paths} : buffer(library.queue->memory(), length);
    return stored.and_then([&](id<MTLBuffer> paths) {
        drawing.paths = paths;
        auto pass = scene_pass<material_method_traced>(drawing);
        pass.grid = MTLSizeMake(lens.width, rows, 1U);
        pass.textures = std::move(planes);
        pass.arguments.push_back({.slot = material_slot_paths, .value = Range{.buffer = paths}});
        pass.group = square(material_path_side);
        pass.weight = static_cast<double>(rays_at_surface * std::min(steps, std::size_t{material_path_steps}));
        pass.cut = scheduling_axis_flags_y;
        return gathered(schedule, std::move(pass), first, samples, rounds, progress, workload.value());
    });
}

// --- [FORMING_PIXELS]

auto sampler_for(material_scene& scene, const std::shared_ptr<const Surface_rows>& surface, std::size_t count, std::vector<std::shared_ptr<const Surface_rows>>& idle)
    -> std::expected<std::reference_wrapper<material_sampler>, Failure> {
    auto& held = scene.samplers;
    const auto known = held.find(surface);
    const auto opened = [&] {
        const auto room = static_cast<std::uint64_t>(static_cast<double>(held_share) * static_cast<double>(scene.library->room())) / count;
        return graphics::materials::open_sampler(*surface->source, std::min(room, Sampled_surface::usual_memory), scheduling_pace_shared).transform([&](auto made) {
            return std::ref(*held.emplace(surface, std::move(made)).first->second);
        });
    };
    const auto changed = [&] {
        const auto fits = [&](const auto& prior) { return surface->key->continues(*prior->key) && prior->source->spatial == surface->source->spatial; };
        const auto own = [&](const auto& prior) { return prior->source->owner == surface->source->owner; };
        auto candidates = idle | std::views::filter(fits);
        const auto match = std::ranges::find_if(candidates, own);
        const auto changed_sampler = [&](auto chosen) {
            auto node = held.extract(*chosen);
            idle.erase(chosen);
            return graphics::materials::edit_sampler(*node.mapped(), *surface->source, !(node.key()->key->around == surface->key->around)).transform([&] {
                node.key() = surface;
                return std::ref(*held.insert(std::move(node)).position->second);
            });
        };
        return candidates.empty() ? opened() : changed_sampler((match == candidates.end() ? candidates.begin() : match).base());
    };
    return known == held.end() ? changed() : std::expected<std::reference_wrapper<material_sampler>, Failure>{std::ref(*known->second)};
}

auto form_picture(material_scene& scene, const Drawing& drawing, const material_shot& shot, const Formed_picture& former) -> std::expected<Formed_picture, Failure> {
    const auto& shapes = *drawing.shapes;
    const auto& tables = shapes.tables();
    Value_key asked{};
    asked.add(sized(shot.view, drawing.size), shot.sampling.seed, shot.sampling.exterior_ior);
    const bool met = former.contents != 0U && former.corners.lock() == tables.corners && former.seen == asked;
    Storing storing{.memory = scene.library->queue->memory()};
    const auto image = [&](MTLPixelFormat format, std::size_t slices = 0U) { return storing.image({.format = format, .extent = drawing.size, .slices = slices}); };
    const auto formed = [&] {
        const id<MTLTexture> places = image(MTLPixelFormatRGBA32Float);
        const id<MTLTexture> steps = image(tables.spatial ? MTLPixelFormatRGBA32Float : MTLPixelFormatRGBA16Float);
        const id<MTLTexture> _Nullable depths = tables.spatial ? image(MTLPixelFormatRGBA32Float) : nil;
        const id<MTLTexture> parts = image(MTLPixelFormatR32Uint);
        const id<MTLTexture> rows = image(MTLPixelFormatRGBA32Float, static_cast<std::size_t>(std::popcount(tables.mask)));
        const auto seen = [&] {
            const material_path_view view{
                .environment = drawing.lighting->environment,
                .reflection = drawing.lighting->mirrored,
                .background = drawing.lighting->distant,
                .view = sized(shot.view, drawing.size),
                .centered = 1U,
                .seed = shot.sampling.seed,
                .exterior_ior = shot.sampling.exterior_ior,
                .shading = material_shading_points
            };
            std::vector<id<MTLTexture> _Nullable> planes(material_plane_count);
            planes[material_plane_places] = places;
            planes[material_plane_steps] = steps;
            planes[material_plane_parts] = parts;
            planes[material_plane_depths] = depths;
            return scene.library->queue->submit([&](Schedule& schedule) { return shade(drawing, schedule, view, shot.sampling.method, std::move(planes)); });
        };
        const std::unique_lock forming{scene.forming};
        const auto contents = met ? former.contents : scene.numbered();
        std::vector<std::shared_ptr<const Surface_rows>> idle{};
        std::ranges::set_difference(std::views::keys(scene.samplers), std::views::keys(tables.samples), std::back_inserter(idle));
        const auto sampled = [&](const auto& entry) {
            const auto& [surface, objects] = entry;
            const material_points points{
                .places = places,
                .steps = steps,
                .slots = parts,
                .objects = objects.data(),
                .object_count = objects.size(),
                .contents = contents,
            };
            return sampler_for(scene, surface, tables.samples.size(), idle).and_then([&](material_sampler& sampler) {
                return graphics::materials::form_rows(sampler, points, surface->source->spatial ? depths : nil, rows, tables.mask, drawing.progress);
            });
        };
        return storing.outcome.and_then(seen).and_then([&](std::uint32_t) { return each(tables.samples, sampled); }).transform([&] {
            std::ranges::for_each(idle, [&](const auto& surface) { scene.samplers.erase(surface); });
            return Formed_picture{.corners = tables.corners, .seen = std::move(asked), .contents = contents, .edit = shapes.edit, .held = tables.mask, .rows = rows, .parts = parts};
        });
    };
    const bool stands = met && former.edit == shapes.edit && former.held == tables.mask;
    return tables.mask == 0U || stands ? std::expected<Formed_picture, Failure>{stands ? former : Formed_picture{}} : formed();
}

// --- [DENOISING]

auto same(MTLSize first, MTLSize second) -> bool { return first.width == second.width && first.height == second.height; }

auto settled(std::invocable<void**> auto call) -> std::expected<void, Failure> {
    void* reported = nullptr;
    const scheduling_status status = call(&reported);
    NSError* const _Nullable error = (__bridge_transfer NSError*)reported;
    return status == scheduling_status_done ? std::expected<void, Failure>{} : failure(error, "a denoised picture", static_cast<Cause>(status));
}

auto resized(const Library& library, material_scene::Denoiser held, MTLSize traced, MTLSize shown, bool filters) -> std::expected<material_scene::Denoiser, Failure> {
    const auto device = library.device();
    const bool scales = !filters || reconstruction_support_read(device).temporal_enlargement.metal4 != 0U;
    const auto stated = std::span{frame_planes}.first(filters ? frame_planes.size() : 1U + material_guide_count);
    const auto plane = [](MTLPixelFormat format, MTLSize extent) static {
        return Transient{.content = Shape{.format = format, .extent = extent, .usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | MTLTextureUsageRenderTarget}};
    };
    auto requests = stated
                    | std::views::transform([&](const Frame_plane& row) { return plane(row.role == reconstruction_history_role_motion && !filters ? MTLPixelFormatRG16Float : row.format, traced); })
                    | std::ranges::to<std::vector>();
    requests.append_range(std::views::repeat(plane(MTLPixelFormatRGBA16Float, shown), scales ? 1 : 0));
    const auto opened = [&] {
        reconstruction_scaler* made = nullptr;
        return settled([&](void* _Nullable* error) { return reconstruction_scaler_create(device, &made, error); }).transform([&] { held.scaler = {made, reconstruction_scaler_destroy}; });
    };
    const auto placed = [&](const Transients& made) {
        std::ranges::for_each(std::views::indices(stated.size()), [&](std::size_t index) { held.planes[stated[index].role] = made.texture(index); });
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
        return drawing.shapes->library->queue->steps(std::span{&operation, 1UZ}).and_then([&](const auto& steps) { return schedule.run(steps); });
    };

    // --- [LIGHT]

    const auto lit = [&] {
        auto guides = inside;
        guides.shading = material_shading_guides;
        std::vector<id<MTLTexture> _Nullable> chosen(material_plane_count);
        std::ranges::transform(
            std::span{frame_planes}.subspan(1U, material_guide_count), std::span{chosen}.subspan(material_plane_guides).begin(), [&](const Frame_plane& row) { return planes[row.role]; });
        return shade(drawing, schedule, guides, material_method_denoised, std::move(chosen)).and_then([&](std::uint32_t) {
            return trace(drawing, schedule, inside, frame.samples, {planes[reconstruction_history_role_light], planes[reconstruction_history_role_reflected]});
        });
    };
    const auto filtered = [&] {
        auto history = reconstruction_frame_history_live;
        history.view = {.current = inside.view, .previous = inside.previous, .objects = 0U};
        return planned(planner_of<&reconstruction_history_plan>, history, denoiser.traced, planes);
    };

    // --- [ENLARGING]

    const auto enlarged = [&] {
        const reconstruction_guides guides{
            .diffuse_albedo = planes[reconstruction_history_role_diffuse_albedo],
            .specular_albedo = planes[reconstruction_history_role_specular_albedo],
            .normal = planes[reconstruction_history_role_normal],
            .roughness = planes[reconstruction_history_role_roughness],
            .reflections = planes[reconstruction_history_role_reflections]
        };
        const reconstruction_frame scaled{
            .color = planes[denoiser.filters ? reconstruction_history_role_picture : reconstruction_history_role_light],
            .output = denoiser.moving,
            .motion = planes[reconstruction_history_role_motion],
            .depth = planes[reconstruction_history_role_depth],
            .reactive = planes[reconstruction_history_role_changes],
            .guides = denoiser.filters ? nullptr : &guides,
            .view = inside.view,
            .reset = frame.follows ? 0U : 1U
        };
        const std::array inputs{filled(scaled.color), filled(scaled.motion), filled(scaled.depth), filled(scaled.reactive)};
        const std::array detail{filled(guides.diffuse_albedo), filled(guides.specular_albedo), filled(guides.normal), filled(guides.roughness), filled(guides.reflections)};
        const auto reads = std::views::concat(inputs, std::span{detail}.first(scaled.guides != nullptr ? detail.size() : 0UZ)) | std::views::join;
        std::vector<Access> touched{{.resource = denoiser.moving, .written = true}};
        touched.append_range(reads | std::views::transform([](id<MTLTexture> plane) static { return Access{.resource = plane}; }));
        const Framework scaling{.touched = std::move(touched), .encode = [&](id<MTL4CommandBuffer> commands) {
                                    void* used = nullptr;
                                    return settled([&](void* _Nullable* error) { return reconstruction_scaler_encode(denoiser.scaler.get(), &scaled, commands, &used, error); }).transform([&] {
                                        return (__bridge_transfer id<NSObject>)used;
                                    });
                                }};
        return schedule.run(scaling);
    };

    // --- [FINISHING]

    const auto led = [&] {
        const reconstruction_refinement refinement{
            .part = {.x = frame.view.corner.x, .y = frame.view.corner.y, .width = static_cast<std::uint32_t>(drawing.size.width), .height = static_cast<std::uint32_t>(drawing.size.height)},
            .jitter = inside.view.jitter,
            .frame = frame.rested.value_or(0U),
            .samples = static_cast<float>(std::min(frame.samples, std::uint32_t{UINT16_MAX})),
            .settled = static_cast<float>(frame.settled)
        };
        std::array<id<MTLTexture>, reconstruction_refinement_role_picture + 1U> images{};
        images[reconstruction_refinement_role_light] = frame.rested ? planes[reconstruction_history_role_light] : nil;
        images[reconstruction_refinement_role_moving] = denoiser.moving;
        images[reconstruction_refinement_role_picture] = output;
        return planned(planner_of<&reconstruction_refinement_plan>, refinement, MTLSizeMake(output.width, output.height, 1U), images);
    };
    return lit()
        .and_then([&](std::uint32_t) { return denoiser.filters ? filtered() : std::expected<void, Failure>{}; })
        .and_then([&] { return denoiser.scaler != nullptr ? enlarged() : std::expected<void, Failure>{}; })
        .and_then(led);
}

// --- [REQUIREMENTS]

auto takes(std::span<const material_shot> shots, material_method method) -> bool {
    return std::ranges::contains(shots, method, [](const material_shot& shot) static { return shot.sampling.method; });
}

auto accepted(const Library& library, std::span<const material_shot> shots, std::span<const id<MTLTexture> _Nullable, plane_count> planes) -> std::expected<void, Failure> {
    const id<MTLTexture> radiance = planes.front();
    const id<MTLTexture> reflected = planes[material_plane_reflected];
    const id<MTLTexture> named = planes[material_plane_identities];
    const bool gathers = std::ranges::any_of(shots, [](const material_shot& shot) static { return shot.sampling.method != material_method_denoised; });
    const auto holds_light = [&](id<MTLTexture> plane) {
        const auto format = plane.pixelFormat;
        return accepts(library, plane, MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite)
               && (format == MTLPixelFormatRGBA32Float || (format == MTLPixelFormatRGBA16Float && !takes(shots, material_method_traced)));
    };
    const auto written = [&](id<MTLTexture> plane) { return plane == nil || accepts(library, plane, MTLTextureUsageShaderWrite); };
    const auto matches = [&](id<MTLTexture> plane) { return plane == nil || (plane.width == radiance.width && plane.height == radiance.height); };
    const bool identified = named == nil || (accepts(library, named, MTLTextureUsageShaderWrite, MTLDataTypeUInt) && named.pixelFormat == MTLPixelFormatRG32Uint);
    const auto stated = [&](const auto& entry) {
        const auto& [index, shot] = entry;
        const auto& sampling = shot.sampling;
        const auto place = std::format("shots[{}]", index);
        const auto ruled = [&](bool holds, std::string_view reason) { return Rule{.holds = holds, .reason = reason, .control = place}; };
        const bool walks = sampling.bounces <= material_most_bounces && sampling.scatterings != 0U && sampling.scatterings <= material_most_scatterings;
        return valid(
            {ruled(sampling.method <= material_method_surfaces, "names no method"),
                ruled(usable(shot.view), "needs a camera at a finite place with a lens that states its own window"),
                ruled(usable(shot.focus), "needs a focal length and a distance that is sharp above 0, or an f-number of 0"),
                ruled(sampling.samples != 0U && sampling.samples <= most_samples, "takes 1 to 65,536 samples"),
                ruled(walks, "takes up to 64 bounces and 1 to 256 scattering events"),
                ruled(sampling.scale >= 0.0F && std::isfinite(sampling.scale), "has a negative or endless scale"),
                ruled(shading_camera_codes_depth(shot.view.depth) || (planes[depth_plane] == nil && sampling.method != material_method_denoised), "codes no depth, which its picture needs"),
                ruled(sampling.settled < most_samples, "takes up to 65,535 samples to finish a picture at rest")});
    };
    return valid({{.holds = !shots.empty() && radiance != nil && radiance.width >= shots.size() && radiance.width % shots.size() == 0U,
                      .reason = "the picture takes one or more shots side by side, each of one width"},
                     {.holds = radiance.device == library.device(), .reason = "the picture and the scene use different devices"},
                     {.holds = reflected == nil || !takes(shots, material_method_denoised), .cause = Cause::unsupported, .reason = "a denoised picture keeps no mirrored light apart"},
                     {.holds = (gathers ? holds_light(radiance) : written(radiance)) && (reflected == nil || holds_light(reflected)),
                         .reason = "light gathers in a readable and writable RGBA texture, of 32-bit floats for traced light and 16 or 32 for any other"},
                     {.holds = identified && std::ranges::all_of(planes.subspan(material_plane_guides, material_guide_count), written) && std::ranges::all_of(planes, matches),
                         .reason = "the planes beside the light must be writable at its size, floating point but for the RG32Uint identities"}})
        .and_then([&] { return each(std::views::enumerate(shots), stated); });
}

// --- [RENDERING]

auto light_key(const Drawing& drawing, const material_shot& shot) -> Value_key {
    auto sampling = shot.sampling;
    sampling.samples = sampling.settled = 0U;
    return Value_key{Value_key{}.add(sized(shot.view, drawing.size), sampling, shot.centered, shot.focus.f_number > 0.0F ? shot.focus : imaging_lens_focus{})};
}

auto draw_shot(Drawing& drawing, Schedule& schedule, const material_shot& shot, std::size_t index, std::optional<material_scene::Drawn_shot> held, const Formed_picture& formed)
    -> std::expected<Drawn_part, Failure> {
    const auto& shapes = *drawing.shapes;
    const auto& library = *shapes.library;
    const auto& planes = drawing.planes;
    const auto& sampling = shot.sampling;
    const auto size = drawing.size;
    const id<MTLTexture> _Nullable reflected = planes[material_plane_reflected];
    const auto asked = light_key(drawing, shot);
    const bool denoised = sampling.method == material_method_denoised;
    const bool surfaces = sampling.method == material_method_surfaces;
    auto known = shot.restarts == 0U ? std::move(held) : std::nullopt;
    const bool stands = known && known->asked == asked && known->edit == shapes.edit && known->reflected.shows(reflected) && known->lighting.lock() == drawing.lighting;
    const auto start = stands && !denoised ? known->samples : 0U;
    const auto view_at = [&](MTLSize extent) {
        return material_path_view{
            .environment = drawing.lighting->environment,
            .reflection = drawing.lighting->mirrored,
            .background = drawing.lighting->distant,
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
            .shading = surfaces ? material_shading_surfaces : material_shading_light,
            .focus = shot.focus,
            .formed = formed.held,
            .masks = drawing.lamps.masks != nil ? drawing.lamps.masks.gpuAddress : 0U
        };
    };
    const auto targets = [&](material_shading shading) {
        const bool guiding = shading == material_shading_guides;
        const auto first = guiding ? std::size_t{material_plane_guides} : 0UZ;
        std::vector<id<MTLTexture> _Nullable> chosen(material_plane_count);
        std::ranges::copy(guiding ? planes.subspan(first) : planes.first(material_plane_guides), std::span{chosen}.subspan(first).begin());
        chosen[material_plane_formed_rows] = formed.rows;
        chosen[material_plane_formed_parts] = formed.parts;
        return chosen;
    };
    const auto drawn = [&](std::uint32_t samples) {
        return material_scene::Drawn_shot{
            .view = shot.view,
            .lighting = drawing.lighting,
            .asked = asked,
            .reflected = material_scene::Seen_plane::of(reflected),
            .guides = {std::from_range, drawing.guides() | std::views::transform(material_scene::Seen_plane::of)},
            .edit = shapes.edit,
            .samples = samples,
            .size = size,
            .formed = formed
        };
    };

    // --- [GUIDES]

    const bool guided = std::ranges::any_of(drawing.guides(), [](id<MTLTexture> plane) static { return plane != nil; });
    const auto shows = [](const material_scene::Seen_plane& seen, id<MTLTexture> plane) static { return seen.shows(plane); };
    const bool stays = stands && std::ranges::equal(known->guides, drawing.guides(), shows) && (!denoised || known->rested > 0U);
    const auto guide = [&] {
        auto view = view_at(size);
        view.centered = 1U;
        view.shading = material_shading_guides;
        return shade(drawing, schedule, view, sampling.method, targets(view.shading));
    };

    // --- [GATHERED]

    const auto added = [&] {
        const auto view = view_at(size);
        return (sampling.method == material_method_traced ? trace(drawing, schedule, view, sampling.samples, {planes[material_plane_radiance], planes[material_plane_reflected]}, drawing.progress)
                                                          : shade(drawing, schedule, view, sampling.method, targets(view.shading), sampling.samples, drawing.progress))
            .transform([&](std::uint32_t done) { return Drawn_part{.shown = drawn(std::saturating_add(start, done)), .whole = done == sampling.samples}; });
    };

    // --- [DENOISED]

    const auto cleaned = [&] {
        const auto device = library.device();
        const auto matrices = shading_camera_matrices_of(shot.view);
        const bool filtered = matrices.exact == 0U || matrices.stores_depth == 0U || reconstruction_support_read(device).denoised_enlargement.metal4 == 0U;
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
                .settled = sampling.settled != 0U ? sampling.settled : material_usual_settled,
                .follows = follows,
                .rested = rests ? std::optional{known->rested} : std::nullopt
            };
            frame.view.view.jitter = reconstruction_jitter(frames);
            frame.view.centered = 1U;
            frame.view.seed += frames;
            return denoise(drawing, schedule, frame, denoiser).transform([&] {
                const auto area = std::uint64_t{size.width} * size.height;
                const auto paths = std::uint64_t{sampling.samples} * denoiser.traced.width * denoiser.traced.height;
                const auto traced_paths = frame.rested ? std::min(known->traced + paths, most_samples * area) : 0U;
                auto shown = drawn(static_cast<std::uint32_t>(traced_paths / area));
                shown.frames = frames + 1U;
                shown.rested = frame.rested.transform([](std::uint32_t count) static { return std::saturating_add(count, 1U); }).value_or(0U);
                shown.traced = traced_paths;
                shown.denoiser = std::move(denoiser);
                return Drawn_part{.shown = std::move(shown), .whole = true};
            });
        };
        auto denoiser = std::move(prior).value_or(material_scene::Denoiser{});
        return (follows ? std::expected<material_scene::Denoiser, Failure>{std::move(denoiser)} : resized(library, std::move(denoiser), traced, size, filtered)).and_then(draw);
    };
    return (guided && !stays ? guide() : std::expected<std::uint32_t, Failure>{}).and_then([&](std::uint32_t) { return denoised ? cleaned() : added(); });
}

auto render(material_scene& scene,
    const std::shared_ptr<const Shapes>& shapes,
    const std::shared_ptr<const Lighting>& lighting,
    std::span<const material_shot> shots,
    std::span<const id<MTLTexture> _Nullable, plane_count> planes,
    id<MTLTexture> _Nullable follows,
    scheduling_pace pace,
    const Progress& progress) -> std::expected<void, Failure> {
    const auto& library = *scene.library;
    const id<MTLTexture> radiance = planes.front();
    const auto slots = std::views::indices(shots.size());
    const bool traced = takes(shots, material_method_traced);
    const bool guided = std::ranges::any_of(planes.subspan(material_plane_guides), [](id<MTLTexture> plane) static { return plane != nil; });
    const auto lined = [&](material_method method) -> std::expected<std::optional<Pass>, Failure> {
        const auto uses = [&](const material_shot& shot) {
            const auto chosen = shot.sampling.method;
            const bool needed = method == material_method_traced ? chosen == material_method_traced || chosen == material_method_denoised : guided || chosen != material_method_traced;
            return needed && takes_rays(*shapes, chosen);
        };
        return std::ranges::any_of(shots, uses) ? openings_of(library, *shapes->rays, method, progress).transform([](Pass pass) static { return std::optional{std::move(pass)}; })
                                                : std::expected<std::optional<Pass>, Failure>{};
    };
    const auto drawn = [&] -> std::expected<void, Failure> {
        struct Readied {
            Drawing drawing;
            std::vector<Formed_picture> formed{};
        };

        const auto held = scene.reserved(filled(follows).value_or(radiance), radiance);
        const auto& [source, target, _] = held;
        const auto carried = [&] {
            auto prior = std::exchange(source->shots, {});
            std::ranges::for_each(prior | std::views::take(source != target ? std::ssize(prior) : 0), [](material_scene::Drawn_shot& shot) static {
                shot.samples = 0U;
                shot.guides.clear();
            });
            return prior;
        };
        const auto lit = [&](Lamps lamps) {
            return lined(material_method_traced).and_then([&](std::optional<Pass> traced_pass) {
                return lined(material_method_shaded).transform([&](std::optional<Pass> shaded_pass) {
                    return Readied{
                        .drawing = {
                            .shapes = shapes,
                            .lighting = lighting,
                            .lamps = std::move(lamps),
                            .progress = progress,
                            .size = MTLSizeMake(radiance.width / shots.size(), radiance.height, 1U),
                            .planes = planes,
                            .traced = std::move(traced_pass),
                            .shaded = std::move(shaded_pass),
                            .paths = source->paths
                        }
                    };
                });
            });
        };
        const auto formed = [&](Readied ready) {
            return traverse(slots, [&](std::size_t at) {
                const auto& shot = shots[at];
                const auto former = at < source->shots.size() ? source->shots[at].formed : Formed_picture{};
                return shot.sampling.method == material_method_formed ? form_picture(scene, ready.drawing, shot, former) : std::expected<Formed_picture, Failure>{};
            }).transform([&](std::vector<Formed_picture> pictures) {
                ready.formed = std::move(pictures);
                return std::move(ready);
            });
        };
        const auto passed_on = [&](Failure cause) -> std::expected<Readied, Failure> {
            scene.settle(held, carried());
            return std::unexpected{std::move(cause)};
        };
        const auto painted = [&](Readied ready) {
            auto prior = carried();
            prior.resize(prior.size() == shots.size() ? prior.size() : 0UZ);
            target->shots.clear();
            const auto paint = [&](Schedule& schedule) {
                return traverse(slots, [&](std::size_t at) {
                    auto before = prior.empty() ? std::nullopt : std::optional{std::move(prior[at])};
                    const auto left = [&] { return Drawn_part{.shown = std::move(before).value_or(material_scene::Drawn_shot{}), .whole = false}; };
                    return stopped(borrowed(progress.cancelled)) ? std::expected<Drawn_part, Failure>{left()} : draw_shot(ready.drawing, schedule, shots[at], at, std::move(before), ready.formed[at]);
                });
            };
            const auto kept = [&](std::vector<Drawn_part> parts) -> std::expected<void, Failure> {
                target->paths = ready.drawing.paths;
                scene.settle(held, parts | std::views::transform([](Drawn_part& part) static { return std::move(part.shown); }) | std::ranges::to<std::vector>());
                return std::ranges::all_of(parts, &Drawn_part::whole) ? std::expected<void, Failure>{} : failure(Cause::cancelled, "the caller stopped the picture");
            };
            return library.queue->submit(paint, {.pace = pace.command > 0.0F || traced ? pace : scheduling_pace_frame}).and_then(kept);
        };
        return lamps_of(*lighting, shapes->bounds, library.queue->memory())
            .and_then(lit)
            .and_then(formed)
            .or_else([&](Failure cause) { return cause.cause == Cause::cancelled ? passed_on(std::move(cause)) : std::expected<Readied, Failure>{std::unexpect, std::move(cause)}; })
            .and_then(painted);
    };
    const auto reached = [](const auto& geometry [[clang::lifetimebound]]) static { return geometry ? std::span{geometry->reached} : std::span<const id<MTLAllocation>>{}; };
    const auto& rig = lighting->rig;
    const std::array<id<MTLTexture> _Nullable, 3> panoramas{rig.panorama, rig.reflection.panorama, rig.background.panorama};
    const bool separate = independent(planes, shapes->tables().inputs, reached(shapes->plane), reached(shapes->rays), lighting->reached, std::views::keys(lighting->leveled), panoramas);
    return valid({{.holds = separate, .reason = "the planes of the picture overlap one another or an input of the scene"}}).and_then(drawn);
}

}

// --- [LIFETIME]

auto material_lighting::edit(std::optional<const material_light_sources&> rig) -> std::expected<void, Failure> {
    const std::unique_lock changing{editing_};
    const auto lit = [&](const material_light_sources& sources) {
        return make_lighting(*library_, sources, standing()).transform([&](std::shared_ptr<const Lighting> made) {
            const std::unique_lock held{turn_};
            lit_ = std::move(made);
        });
    };
    return rig ? lit(*rig) : lit(usual_rig(*library_).sources());
}

// --- [LIGHTING_INTERFACE]

auto material_lighting_create(material_library* library, const material_light_sources* _Nullable sources, material_lighting* _Nullable* _Nonnull lighting, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] {
        return graphics::materials::on_device(*library).and_then([&](const Library& opened) {
            auto made = std::make_unique<material_lighting>(opened.shared_from_this());
            return made->edit(borrowed(sources)).transform([&] { *lighting = made.release(); });
        });
    });
}

auto material_lighting_edit(material_lighting* lighting, const material_light_sources* _Nullable sources, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] { return lighting->edit(borrowed(sources)); });
}

auto material_lighting_sources_read(const material_lighting* lighting) noexcept -> material_light_sources { return lighting->standing()->rig; }

auto material_lighting_environment_read(
    const material_lighting* lighting, METAL_OBJECT(MTLTexture) _Nullable* _Nullable radiance, METAL_OBJECT(MTLTexture) _Nullable* _Nullable filtered, shading_light* _Nullable sun) noexcept
    -> shading_light_environment {
    const auto lit = lighting->standing();
    std::ranges::for_each(borrowed(radiance), [&](auto& into) { into = lit->maps.radiance; });
    std::ranges::for_each(borrowed(filtered), [&](auto& into) { into = lit->maps.filtered; });
    std::ranges::for_each(borrowed(sun), [&](shading_light& into) { into = lit->sun.value_or(shading_light{.shape = shading_light_shape_distant}); });
    return lit->environment;
}

auto material_lighting_destroy(material_lighting* _Nullable lighting) noexcept -> void { const std::unique_ptr<material_lighting> ended{lighting}; }

// --- [SCENE]

auto material_scene_supported(const material_library* library) noexcept -> bool {
    return graphics::materials::on_device(*library).transform([](const Library& opened) static { return traces_rays(opened.device()); }).value_or(false);
}

auto material_scene_create(
    material_library* library, const material_shape* shapes, size_t count, const uint32_t* _Nullable cancelled, material_scene* _Nullable* _Nonnull scene, void* _Nullable* _Nullable error) noexcept
    -> scheduling_status {
    return answer(error, [&] {
        std::vector<Held_bake> bakes{};
        return graphics::materials::on_device(*library)
            .and_then([&](const Library& opened) { return formed_shapes(opened, borrowed(shapes, count), nullptr, bakes, {.cancelled = cancelled}); })
            .transform([&](std::shared_ptr<const Shapes> formed) { *scene = std::make_unique<material_scene>(library->state, std::move(formed)).release(); });
    });
}

auto material_scene_edit(material_scene* scene, const material_shape* shapes, size_t count, const uint32_t* _Nullable cancelled, void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] {
        const std::unique_lock editing{scene->editing};
        return formed_shapes(*scene->library, borrowed(shapes, count), scene->standing(), scene->bakes, {.cancelled = cancelled}).transform([&](std::shared_ptr<const Shapes> formed) {
            const std::unique_lock turn{scene->turn};
            scene->shapes = std::move(formed);
        });
    });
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
    void* _Nullable* _Nullable error) noexcept -> scheduling_status {
    return answer(error, [&] -> std::expected<void, Failure> {
        const auto planes = planes_of(*picture);
        const auto stated = borrowed(shots, count <= planes[material_plane_radiance].width ? count : 0UZ);
        const auto lit = [&] -> std::expected<std::shared_ptr<const Lighting>, Failure> {
            const auto& source = lighting != nullptr ? *lighting : scene->usual;
            return valid({{.holds = &source.owner() == scene->library.get(), .reason = "the lighting belongs to another material library"}}).and_then([&] {
                const auto held = source.standing();
                return held ? std::expected<std::shared_ptr<const Lighting>, Failure>{held} : scene->usual.edit().transform([&] { return scene->usual.standing(); });
            });
        };
        const auto ready = [&](const Shapes& shapes) { return shapes.rays || std::ranges::none_of(stated, [&](const material_shot& shot) { return takes_rays(shapes, shot.sampling.method); }); };
        const auto formed = [&] -> std::expected<std::shared_ptr<const Shapes>, Failure> {
            const std::unique_lock editing{scene->editing};
            const auto latest = scene->standing();
            const std::array plane{material_shape{.form = material_form_plane}};
            return ready(*latest) ? std::expected<std::shared_ptr<const Shapes>, Failure>{latest} : with_rays(*latest, plane).transform([&](const std::shared_ptr<const Shapes>& built) {
                const std::unique_lock turn{scene->turn};
                return scene->shapes = built;
            });
        };
        const auto standing = [&] {
            const auto shapes = scene->standing();
            return ready(*shapes) ? std::expected<std::shared_ptr<const Shapes>, Failure>{shapes} : formed();
        };
        return accepted(*scene->library, stated, planes).and_then(lit).and_then([&](const std::shared_ptr<const Lighting>& used) {
            return standing().and_then([&](const std::shared_ptr<const Shapes>& shapes) { return render(*scene, shapes, used, stated, planes, picture->follows, pace, {.cancelled = cancelled}); });
        });
    });
}

auto material_scene_samples_read(const material_scene* scene, METAL_OBJECT(MTLTexture) radiance) noexcept -> std::uint32_t {
    const auto found = scene->drawn_into(radiance);
    const auto counted = [&] {
        const std::unique_lock turn{found->turn};
        const bool stands = !found->shots.empty() && scene->drawn_into(radiance) == found;
        return stands ? std::ranges::min(found->shots | std::views::transform(&material_scene::Drawn_shot::samples)) : 0U;
    };
    return found ? counted() : 0U;
}

auto material_scene_destroy(material_scene* _Nullable scene) noexcept -> void { const std::unique_ptr<material_scene> ended{scene}; }

#pragma clang assume_nonnull end
