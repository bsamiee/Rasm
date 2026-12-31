#pragma once

#include <chrono>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <vector>

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>

#include "graphics/scheduling/transients.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/viewport/passes.hxx"

#include "surfaces.h"
#include "surfaces.hxx"

namespace rhino::shading {

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SURFACES]

struct Mapped_coordinates;
struct Mapping;
struct Mesh_entry;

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

class Mesh_cache {
public:
    Mesh_cache() = default;
    Mesh_cache(Mesh_cache&&) = delete("background mesh tasks hold its dispatch group");
    auto operator=(Mesh_cache&&) -> Mesh_cache& = delete("background mesh tasks hold its dispatch group");

    auto afterwards(std::function<void()> work) const -> void;

private:
    friend struct Layout;

    std::multimap<unsigned int, std::weak_ptr<Mesh_entry>> entries_{};
    dispatch_group_t _Nonnull group_{dispatch_group_create()};
};

// --- [SCENES]

struct Ball {
    ON_3dPoint middle;
    double radius{};
};

struct Layout {
    struct Source {
        std::shared_ptr<const std::vector<Surface>> surfaces;
        std::uint64_t changes{};
        std::uint64_t formed{};
        ON_UUID mode;
        id<MTLDevice> _Nonnull device;

        auto operator==(const Source&) const -> bool = default;
    };

    struct Piece {
        Part row{};
        id<MTLBuffer> _Nonnull indices;
    };

    struct Placed {
        ON_Xform to_document;
        ON_3dVector reach;
        std::uint64_t identity{};
        std::uint32_t part{};
        std::uint32_t surface{};
    };

    struct Retained {
        std::vector<std::shared_ptr<const Mesh_entry>> meshes{};
        std::vector<std::shared_ptr<const Mapped_coordinates>> coordinates{};
    };

    Source source;
    ON_Xform seen_through;
    double meters{};
    bool turns{};
    bool whole{true};
    std::flat_map<std::uint32_t, rhino_status> slots{};
    Retained retained{};
    std::vector<id<MTLResource>> resources{};
    std::vector<Piece> parts{};
    std::vector<Placed> instances{};
    std::vector<std::vector<std::reference_wrapper<const CRhinoObject>>> paths{};
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> numbers{};
    ankerl::unordered_dense::map<ON_UUID, std::uint32_t, ON_UuidHasher> objects{};
    ankerl::unordered_dense::map<ON_UUID, std::vector<std::uint32_t>, ON_UuidHasher> placed{};
    std::vector<Ball> balls{};
    std::vector<Instance> rows{};
    id<MTLBuffer> _Nullable part_rows{};
    id<MTLBuffer> _Nullable instance_rows{};

    static auto of(
        const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, std::optional<std::chrono::nanoseconds> wait)
        -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error>;

    auto serves(Source wanted, const CRhinoDisplayPipeline& pipeline) const -> bool;
};

struct Scene {
    std::shared_ptr<const Layout> layout;
    ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions;
    std::vector<Ball> balls{};
    id<MTLBuffer> _Nullable instance_rows{};

    static auto of(const graphics::scheduling::Memory& memory, std::shared_ptr<const Layout> layout, ankerl::unordered_dense::map<ON_UUID, ON_Xform, ON_UuidHasher> motions)
        -> std::expected<std::shared_ptr<const Scene>, values::Rhino_error>;

    auto part_of(std::uint32_t instance) const [[clang::lifetimebound]] -> const Layout::Piece& { return layout->parts[layout->instances[instance].part]; }

    auto number_in(const Scene& then, std::uint32_t instance) const -> std::uint32_t;
};

// --- [VIEWS]

struct Run {
    std::uint32_t part;
    rhino_range rows;
    bool clipped;
    bool shown;
};

struct Shaded_view {
    Camera camera;
    ON_Xform world_to_clip;
    std::shared_ptr<const Scene> scene;
    std::shared_ptr<const std::vector<Visible>> instances;
    std::vector<ON_UUID> planes;
    std::vector<Visible> rows{};
    viewport::Pass::Format format;
    ON_UUID viewport_id;
    ON_2iSize size;
    int stereo_eye{};
    std::uint64_t generation{};

    static auto of(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const Scene> scene, std::optional<const Shaded_view&> before)
        -> std::expected<Shaded_view, values::Rhino_error>;

    auto shows_same(const Shaded_view& other) const -> bool;

    auto in_frustum(const ON_3dPoint& eye) const -> std::vector<Visible>;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto runs_of(const Layout& layout, std::span<const Visible> rows) -> std::vector<Run>;

}
