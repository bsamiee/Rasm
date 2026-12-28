#pragma once

#import <Metal/Metal.h>
#include <ankerl/unordered_dense.h>
#include <dispatch/dispatch.h>

#include <chrono>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <future>
#include <map>
#include <memory>
#include <optional>
#include <span>
#include <tuple>
#include <type_traits>
#include <utility>
#include <variant>
#include <vector>

#include "graphics/scheduling/transients.hxx"
#include "rhino/boundary.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/threads.hxx"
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
    bool lent{};

    auto operator==(const Render_meshes&) const -> bool = default;
};

struct Custom_meshes {
    struct Part {
        std::shared_ptr<const ON_Mesh> mesh;
        ON_Xform to_object;
    };

    std::vector<Part> parts;
    std::size_t vertices;
    ON__UINT32 hash;
    bool incomplete;
    bool turns;
    bool recolored;

    auto operator==(const Custom_meshes& other) const -> bool { return hash == other.hash && vertices == other.vertices && incomplete == other.incomplete; }
};

struct Limit_mesh {
    ON_SubDMesh mesh;
    ON_SubDRef faces;

    auto operator==(const Limit_mesh& other) const -> bool { return mesh.ContentSerialNumber() == other.mesh.ContentSerialNumber(); }
};

struct Mesh_source : std::variant<Render_meshes, Custom_meshes, Limit_mesh> {
    using variant::variant;

    static auto of(const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<Mesh_source, values::Rhino_error>;

    auto lent() const -> bool;

    auto turns() const -> bool;
};

struct Mesh {
    Mesh_source source;
    ON_3dPoint middle;
    ON_3dVector reach;
    std::vector<std::uint32_t> starts;
    std::vector<unsigned int> subd_faces;
    id<MTLBuffer> _Nonnull vertices;
    id<MTLBuffer> _Nonnull indices;

    static auto of(const graphics::scheduling::Memory& memory, Mesh_source source) -> std::expected<Mesh, values::Rhino_error>;

    auto triangles(const CRhinoObject& object, std::span<const ON_COMPONENT_INDEX> faces) const -> std::expected<std::vector<rhino_range>, values::Rhino_error>;

    auto coordinates(const graphics::scheduling::Memory& memory, const ON_TextureMapping& mapping) const -> std::expected<id<MTLBuffer>, values::Rhino_error>;
};

class Workers {
public:
    template <std::invocable Make>
    auto start(Make make) const -> std::shared_future<std::invoke_result_t<Make&>> {
        auto job = std::make_unique<Job<std::invoke_result_t<Make&>>>(Job<std::invoke_result_t<Make&>>{.task = std::packaged_task<std::invoke_result_t<Make&>()>{std::move(make)}});
        auto made = job->task.get_future().share();
        dispatch_group_async_f(group_, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0U), job.release(), Job<std::invoke_result_t<Make&>>::run);
        return made;
    }

    auto wait(dispatch_time_t until) const -> void { std::ignore = dispatch_group_wait(group_, until); }

    template <std::invocable Work>
    auto afterwards(Work work) const -> void {
        dispatch_group_notify_f(group_, dispatch_get_main_queue(), std::make_unique<Work>(std::move(work)).release(), [](void* _Nullable context) static noexcept {
            values::contain([context] {
                const std::unique_ptr<Work> held{static_cast<Work*>(context)};
                std::invoke(*held);
            });
        });
    }

private:
    template <typename Result>
    struct Job {
        std::packaged_task<Result()> task;

        static auto run(void* _Nullable context) noexcept -> void {
            const std::unique_ptr<Job, values::Release_on_main_thread<Job>> held{static_cast<Job*>(context)};
            std::invoke(held->task);
        }
    };

    dispatch_group_t _Nonnull group_{dispatch_group_create()};
};

template <typename Made>
struct Formed {
    std::shared_future<std::expected<Made, values::Rhino_error>> made;

    auto ready() const -> bool { return made.wait_for(std::chrono::seconds::zero()) == std::future_status::ready; }
};

class Mesh_cache {
public:
    struct Entry {
        Mesh_source source;
        id<MTLDevice> _Nonnull device;
        Formed<std::shared_ptr<const Mesh>> mesh;
        std::map<ON__UINT32, std::weak_ptr<const Formed<id<MTLBuffer>>>> mapped{};
    };

    auto find(const graphics::scheduling::Memory& memory, const CRhinoObject& object, const CRhinoDisplayPipeline& pipeline) -> std::expected<std::shared_ptr<Entry>, values::Rhino_error>;

    auto lay(const graphics::scheduling::Memory& memory, Entry& entry, const std::shared_ptr<const Mapping>& mapping) -> std::shared_ptr<const Formed<id<MTLBuffer>>>;

    auto drop_released() -> void;

    auto workers() const [[clang::lifetimebound]] -> const Workers& { return workers_; }

private:
    std::multimap<unsigned int, std::weak_ptr<Entry>> entries_{};
    Workers workers_{};
};

// --- [SCENES]

struct Slot {
    std::uint32_t area{};
    rhino_status status{rhino_status_done};
};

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

    struct Part {
        rhino_shading_part row;
        id<MTLBuffer> _Nonnull indices;
        std::vector<id<MTLResource>> resources;
    };

    struct Instance {
        ON_Xform to_document;
        ON_3dVector reach;
        std::uint64_t identity{};
        std::uint32_t part{};
        std::uint32_t surface{};
    };

    struct Form {
        std::shared_ptr<Mesh_cache::Entry> entry;
        std::shared_ptr<const Formed<id<MTLBuffer>>> coordinates{};

        auto ready(const Surface& surface) const -> bool { return entry->mesh.ready() && (surface.mapping == nullptr || (coordinates != nullptr && coordinates->ready())); }
    };

    Source source;
    ON_Xform seen_through;
    double meters{};
    bool turns{};
    bool whole{true};
    std::map<std::uint32_t, Slot> slots{};
    std::vector<Form> forms{};
    std::vector<Part> parts{};
    std::vector<Instance> instances{};
    std::vector<std::vector<std::reference_wrapper<const CRhinoObject>>> paths{};
    ankerl::unordered_dense::map<std::uint64_t, std::uint32_t> numbers{};
    ankerl::unordered_dense::map<ON_UUID, std::uint32_t, ON_UuidHasher> objects{};
    ankerl::unordered_dense::map<ON_UUID, std::vector<std::uint32_t>, ON_UuidHasher> placed{};
    std::vector<Ball> balls{};
    std::vector<rhino_shading_instance> rows{};
    id<MTLBuffer> _Nullable part_rows{};
    id<MTLBuffer> _Nullable instance_rows{};

    static auto of(const CRhinoDoc& document, const CRhinoDisplayPipeline& pipeline, const graphics::scheduling::Memory& memory, Source source, Mesh_cache& meshes, dispatch_time_t until)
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

    auto part_of(std::uint32_t instance) const [[clang::lifetimebound]] -> const Layout::Part& { return layout->parts[layout->instances[instance].part]; }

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

auto runs_of(const Layout& layout, std::span<const rhino_shading_visible> rows) -> std::vector<Run>;

}
