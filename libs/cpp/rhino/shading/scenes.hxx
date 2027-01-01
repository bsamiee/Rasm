#pragma once

#include <chrono>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <map>
#include <memory>
#include <optional>
#include <ranges>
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

struct Surfaces {
    std::vector<Surface> rows;
    std::flat_set<std::uint32_t> slots{std::from_range, rows | std::views::transform(&Surface::slot)};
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
    ON_3dPoint middle{ON_3dPoint::Origin};
    double radius{};
};

struct Layout {
    struct Source {
        std::shared_ptr<const Surfaces> surfaces;
        ON_Xform projection;
        std::uint64_t changes{};
        std::uint64_t formed{};
        ON_UUID mode;
        id<MTLDevice> _Nonnull device;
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

    Source source;
    double meters{};
    bool turns{};
    bool whole{true};
    bool retry{};
    std::vector<rhino_status> statuses = std::vector(source.surfaces->slots.size(), rhino_status_done);
    std::vector<std::shared_ptr<const Mesh_entry>> retained_meshes{};
    std::vector<std::shared_ptr<const Mapped_coordinates>> retained_coordinates{};
    std::vector<id<MTLResource>> resources{};
    std::vector<Piece> parts{};
    std::vector<Placed> instances{};
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> numbers{};
    ankerl::unordered_dense::map<ON_UUID, std::vector<std::uint32_t>, ON_UuidHasher> placed{};
    std::vector<Ball> balls{};
    id<MTLBuffer> _Nullable part_rows{};
    id<MTLBuffer> _Nullable instance_rows{};

    static auto of(
        const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, std::optional<std::chrono::nanoseconds> wait)
        -> std::expected<std::shared_ptr<const Layout>, values::Rhino_error>;

    auto serves(const Source& wanted) const -> bool;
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

struct Shaded_view {
    struct Participation {
        std::vector<ON_UUID> planes;
        std::vector<std::uint32_t> masks{};
        std::vector<Visible> instances{};
    };

    Camera camera;
    std::vector<Plane> equations;
    ON_Xform world_to_clip;
    std::shared_ptr<const Scene> scene;
    std::shared_ptr<const Participation> participation;
    std::vector<Visible> rows{};
    id<MTLBuffer> _Nullable lens{};
    viewport::Pass::Format format;
    ON_UUID viewport_id;
    ON_2iSize size;
    int stereo_eye{};
    bool output{};
    std::uint64_t generation{};

    static auto of(const CRhinoDisplayPipeline& pipeline, const viewport::Pass& pass, std::shared_ptr<const Scene> scene, std::optional<const Shaded_view&> before)
        -> std::expected<Shaded_view, values::Rhino_error>;

    auto shows_same(const Shaded_view& other) const -> bool;

    auto prepare(const graphics::scheduling::Memory& memory, const ON_3dPoint& eye) -> std::expected<void, values::Rhino_error>;
};

}
