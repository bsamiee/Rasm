#pragma once

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>

#include <cstdint>
#include <expected>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hxx"
#include "surfaces.h"
#include "surfaces.hxx"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

struct Mapping {
    ON_TextureMapping stated;
    ON__UINT32 content{};
};

struct Surface {
    ON_Xform to_material;
    std::vector<ON_UUID> path;
    std::vector<ON_COMPONENT_INDEX> faces;
    std::shared_ptr<const Mapping> mapping;
    std::uint32_t slot{};
    bool translucent{};

    static auto of(std::span<const rhino_shaded_surface> stated) -> std::expected<std::vector<Surface>, values::Rhino_error>;

    auto whole_object() const -> std::optional<ON_UUID> { return path.size() == 1UZ && faces.empty() ? std::optional{path.front()} : std::nullopt; }
};

// --- [MESHES]

struct Render_meshes {
    std::vector<std::shared_ptr<const ON_Mesh>> meshes;
    ON_COMPONENT_INDEX::TYPE face;

    auto operator==(const Render_meshes&) const -> bool = default;
};

struct Limit_mesh {
    ON_SubDMesh mesh;

    auto operator==(const Limit_mesh& other) const -> bool { return mesh.ContentSerialNumber() == other.mesh.ContentSerialNumber(); }
};

struct Mesh_source : std::variant<Render_meshes, Limit_mesh> {
    using variant::variant;
};

struct Mesh {
    Mesh_source source;
    ON_3dPoint middle;
    ON_3dVector reach;
    std::vector<std::uint32_t> starts;
    std::vector<unsigned int> subd_faces;
    id<MTLBuffer> _Nonnull vertices;
    id<MTLBuffer> _Nonnull indices;

    static auto of(id<MTLDevice> _Nonnull device, Mesh_source source) -> std::expected<Mesh, values::Rhino_error>;

    auto triangles(std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;

    auto coordinates(const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error>;
};

class Mesh_cache {
public:
    struct Entry {
        struct Mapped {
            id<MTLBuffer> _Nonnull coordinates;
            std::uint64_t read{};
        };

        std::shared_ptr<const Mesh> mesh{};
        std::map<ON__UINT32, Mapped> mapped{};
        std::uint64_t read{};

        auto coordinates(const Mapping& mapping) -> std::expected<id<MTLBuffer>, values::Rhino_error>;
    };

    auto find(id<MTLDevice> _Nonnull device, const CRhinoObject& object) -> std::expected<std::reference_wrapper<Entry>, values::Rhino_error>;

    auto drop_unread() -> void;

private:
    std::uint64_t reading_{1U};
    ankerl::unordered_dense::map<unsigned int, Entry> entries_{};
};

// --- [SCENES]

struct Slot {
    std::uint32_t area{};
    rhino_status status{rhino_status_done};
};

struct Scene {
    struct Source {
        std::shared_ptr<const std::vector<Surface>> surfaces;
        ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions;
        std::uint64_t changes{};
        id<MTLDevice> _Nonnull device;

        auto operator==(const Source&) const -> bool = default;
    };

    struct Part {
        rhino_shading_part row;
        id<MTLBuffer> _Nonnull indices;
        std::vector<id<MTLResource>> resources;
    };

    struct Instance {
        ON_3dPoint middle;
        double radius{};
        std::uint64_t identity{};
        std::uint32_t part{};
        std::uint32_t surface{};
    };

    Source source;
    double meters{};
    std::map<std::uint32_t, Slot> slots{};
    std::vector<Part> parts{};
    std::vector<Instance> instances{};
    std::vector<std::vector<std::reference_wrapper<const CRhinoObject>>> paths{};
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> numbers{};
    ankerl::unordered_dense::map<ON_UUID, std::uint32_t, ON_UuidHasher> objects{};
    id<MTLBuffer> _Nullable part_rows{};
    id<MTLBuffer> _Nullable instance_rows{};

    static auto of(const CRhinoDoc& document, Source source, Mesh_cache& meshes) -> std::expected<std::shared_ptr<const Scene>, values::Rhino_error>;

    auto part_of(std::uint32_t instance) const [[clang::lifetimebound]] -> const Part& { return parts[instances[instance].part]; }

    auto number_in(const Scene& then, std::uint32_t instance) const -> std::uint32_t;
};

// --- [VIEWS]

struct Run {
    std::uint32_t part;
    rhino_range rows;
    bool clipped;
    bool shown;
};

struct View {
    rhino_shading_camera camera;
    std::shared_ptr<const Scene> scene;
    std::shared_ptr<const std::vector<rhino_shading_visible>> instances;
    std::vector<ON_UUID> planes;
    std::vector<rhino_shading_visible> rows;
    viewport::Pass::Format format;
    ON_UUID viewport_id;
    ON_2iSize size;
    int stereo_eye{};
    std::uint64_t generation{};

    static auto of(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const Scene> scene, std::optional<const View&> before)
        -> std::expected<View, values::Rhino_error>;

    auto shows_same(const View& other) const -> bool;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

inline constexpr auto packed = [](const auto& at) static { return packed_float3{.x = static_cast<float>(at.x), .y = static_cast<float>(at.y), .z = static_cast<float>(at.z)}; };

auto runs_of(const Scene& scene, std::span<const rhino_shading_visible> rows) -> std::vector<Run>;

}
