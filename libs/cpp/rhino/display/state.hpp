#pragma once

#include <algorithm>
#include <array>
#include <chrono>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <span>
#include <variant>
#include <vector>

#include "rhino/display/display.h"
#include "rhino/display/lists.h"
#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/handles.hpp"
#include "rhino/runtime/main_thread.hpp"
#include "rhino/runtime/status.hpp"

namespace rasm::rhino::display {

// --- [TYPES] ---------------------------------------------------------------------------

using Clock = std::chrono::steady_clock;

enum class Claim : std::uint8_t {
    label,
    tick,
    readout,
    handle,
};

enum class Verdict : std::uint8_t {
    pending,
    accepted,
    refused,
};

// --- [MODELS] --------------------------------------------------------------------------

// --- [FRAMES]

struct Pushed {
    std::optional<std::vector<ON_Light>> lights;
    bool projection{};
    bool depth{};
    bool back_buffer{};
    bool color_write{};
};

// --- [IMAGES]

struct Bitmap {
    std::vector<std::byte> pixels;
    CRhinoCacheHandle cache{};
    std::array<std::array<CRhinoCacheHandle, 3>, 3> slices{};
    CRhinoDisplayEngine::PixelFormat format;
    int width;
    int height;
    int row_stride;
    bool bottom_up;
};

struct Raster {
    unsigned int viewport;
    unsigned int frame;
    std::unique_ptr<CRhinoDib> dib;
};

struct Svg {
    ON_wString text;
    std::vector<Raster> rasters{};
};

using Image = std::variant<Bitmap, Svg>;

// --- [PRIMITIVES]

using Primitive_shape =
    std::variant<rasm_rhino_geometry_primitive, rasm_rhino_place, rasm_rhino_sector, rasm_rhino_path, rasm_rhino_ruler, rasm_rhino_shape, rasm_rhino_label, rasm_rhino_image, rasm_rhino_uuid>;

struct Primitive {
    rasm_rhino_range fill{};
    Primitive_shape shape;
};

struct Program_slot {
    std::uint32_t slot{};
    bool relative{};
};

// --- [ROWS]

using Geometry = std::variant<std::shared_ptr<const ON_Curve>,
                              std::shared_ptr<const ON_Hatch>,
                              std::shared_ptr<const ON_PointCloud>,
                              std::shared_ptr<const ON_Mesh>,
                              std::shared_ptr<const ON_Brep>,
                              std::shared_ptr<const ON_Surface>,
                              std::shared_ptr<const ON_SubD>,
                              std::shared_ptr<const ON_Annotation>,
                              std::shared_ptr<const ON_TextDot>,
                              std::shared_ptr<const ON_Light>,
                              std::shared_ptr<const ON_NurbsCage>,
                              std::shared_ptr<const ON_Viewport>>;

struct Part_facts {
    std::vector<std::uint32_t> reads;
    std::vector<std::uint32_t> writes;
    std::optional<ON_Viewport> projection;
    bool in_cell;
    bool locked;
    bool responsive;
};

struct Rows {
    std::vector<rasm_rhino_component> components;
    std::vector<double> values;
    std::vector<rasm_rhino_operation> operations;
    std::vector<rasm_rhino_scalar> scalars;
    std::vector<rasm_rhino_piece> pieces;
    std::vector<rasm_rhino_format> formats;
    std::vector<rasm_rhino_graduation> graduations;
    std::vector<rasm_rhino_stop> stops;
    std::vector<rasm_rhino_gradient> gradients;
    std::vector<rasm_rhino_style> styles;
    std::vector<rasm_rhino_readout_run> readout_runs;
    std::vector<rasm_rhino_rail> rails;
    std::vector<rasm_rhino_motion> motions;
    std::vector<rasm_rhino_join> joins;
    std::vector<rasm_rhino_drag> drags;
    std::vector<Primitive> primitives;
    std::vector<rasm_rhino_part> parts;
    std::vector<rasm_rhino_cell> cells;
    std::vector<rasm_rhino_panel> panels;
    std::vector<rasm_rhino_key_edit> keys;
    std::vector<rasm_rhino_range> texts;
    std::vector<ON_UUID> objects;
    std::vector<std::reference_wrapper<const ON_Font>> fonts;
    std::vector<Geometry> geometries;
    std::flat_map<std::uint64_t, ON_wString> strings;
    std::vector<std::uint32_t> owners;
    std::flat_map<std::uint64_t, Program_slot> programs{};
    std::vector<std::uint32_t> order;
    std::vector<Part_facts> facts;
    std::size_t stack;
    double longest_transition;
    double scale;
    rasm_rhino_range singular;
    rasm_rhino_range plural;
    rasm_rhino_range frame;
    rasm_rhino_presence_flags presence;
    std::uint32_t alternate;
};

// --- [VALUES]

struct Value {
    double current{};
    double initial{};
    double requested{};
    double from{};
    Clock::time_point changed{};
    rasm_rhino_transition transition{};
};

struct Press {
    std::uint32_t part;
    bool faulted;

    friend auto operator==(const Press&, const Press&) -> bool = default;
};

struct Interaction {
    std::optional<std::uint32_t> hovered{};
    std::optional<Press> pressed{};
    std::optional<std::uint32_t> focused{};
    std::uint32_t modifiers{};

    auto held() const noexcept -> std::optional<std::uint32_t> {
        return pressed.transform([](const Press& press) { return press.part; });
    }

    friend auto operator==(const Interaction&, const Interaction&) -> bool = default;
};

struct Mark_state {
    bool selected{};
    bool locked{};

    friend auto operator==(const Mark_state&, const Mark_state&) -> bool = default;
};

struct Change {
    Clock::time_point at{};
    rasm_rhino_style_state from{};
    rasm_rhino_style_state to{};
};

// --- [BUILDS]

struct Line {
    ON_wString text;
    std::vector<ON_2dPoint> positions;
    ON_2dVector origin;
};

struct Run {
    std::vector<Line> lines;
    std::reference_wrapper<const ON_Font> font;
    ON_2dPoint min;
    ON_2dPoint max;
    double height;
};

struct Stroke {
    std::unique_ptr<ON_Curve> curve;
    CRhinoCacheHandle cache{};
    std::array<ON_Arrowhead::arrow_type, 2> heads{};
    bool inked{};
};

struct Anchor {
    ON_2dPoint at;
    double angle{};
    ON_BoundingBox box;
};

struct Mark {
    Anchor anchor;
    double reach;
    double fade;
    std::uint32_t run;
};

struct Marks {
    std::vector<ON_Line> lines{};
    std::vector<ON_Line> dashes{};
    std::vector<Run> runs{};
    std::vector<Mark> labels{};
    std::vector<double> values{};
    ON_SHA1_Hash digest{};
    ON_SHA1_Hash dashed{};
};

struct Primitive_cache {
    std::vector<Stroke> strokes{};
    std::vector<Run> runs{};
    std::optional<ON_Hatch> fill{};
    std::shared_ptr<const ON_Brep> form{};
    std::unique_ptr<ON_Annotation, std::default_delete<ON_Object>> annotation{};
    CRhinoSubDDisplay subd{};
    std::optional<CDisplayPipelineMaterial> material{};
    CRhinoCacheHandle filled{};
    CRhinoCacheHandle wires{};
    Marks marks{};
    ON_SHA1_Hash digest{};
};

// --- [EVALUATIONS]

struct Placement {
    ON_Xform xform;
    ON_Xform sized;
    ON_Xform inverse;
    ON_3dPoint origin{};
    ON_3dVector offset{};
    double rotation{};
    double shown{};
    double opacity{};
    std::uint32_t copies{};
    rasm_rhino_style_state state{};
    bool visible{};
};

struct Candidate {
    Anchor anchor;
    double depth{};
    std::uint32_t part{};
    std::uint32_t primitive{};
    std::uint32_t run{};
    std::int32_t priority{};
    Claim claim{};
    Verdict verdict{};
};

struct Evaluation {
    std::vector<double> results;
    std::vector<std::uint64_t> stamps;
    std::vector<double> stack;
    std::vector<Placement> placements;
    std::vector<ON_Xform> cell_inverses;
    std::vector<Primitive_cache> built{};
    std::vector<Primitive_cache> ghosted{};
    std::vector<std::optional<Run>> readouts{};
    std::vector<Candidate> candidates{};
    std::vector<ON_3dPoint> points{};
    ON_Xform screen{};
    Clock::time_point at{};
    std::uint64_t revision{};
    double dpi{};
    double point_size{};
    ON_SHA1_Hash formatting{};
    ON_SHA1_Hash digest{};
    unsigned int viewport;
    unsigned int frame{};
    bool dark{};
};

// --- [SERVICES] ------------------------------------------------------------------------

class Host {
public:
    explicit Host(rasm_rhino_handle list) noexcept
        : list_{list} {}

    Host(const Host&) = delete("host owns the SDK object drawing its list");
    Host(Host&&) = delete("host owns the SDK object drawing its list");
    auto operator=(const Host&) -> Host& = delete("host owns the SDK object drawing its list");
    auto operator=(Host&&) -> Host& = delete("host owns the SDK object drawing its list");
    virtual ~Host();

    auto list() const noexcept -> rasm_rhino_handle { return list_; }

    virtual auto shows(const CRhinoViewport& viewport) const -> bool = 0;

    virtual auto extends(const CRhinoViewport&) const -> bool { return false; }

    virtual auto redefined() -> void {}

    auto retire_slot() noexcept -> Protected_region::Retire_holder<Host>& { return retire_node_; }

private:
    rasm_rhino_handle list_;
    Protected_region::Retire_holder<Host> retire_node_{};
};

struct State;

struct List {
    Rows rows{};
    Registration<rasm_rhino_display_callbacks> registration;
    std::weak_ptr<State> state{};
    rasm_rhino_handle handle{};
    std::vector<Value> values{};
    std::vector<Change> changes{};
    std::vector<Mark_state> marked{};
    std::vector<Evaluation> evaluations{};
    std::flat_map<std::uint64_t, Svg> images{};
    std::optional<Rows> pending{};
    Interaction interaction{};
    std::uint64_t revision{};
    std::uint64_t defined{};
    Protected_region::Retire_holder<List> retire_node{};

    auto evaluation(unsigned int viewport) [[clang::lifetimebound]] -> std::optional<Evaluation&> {
        const auto found = std::ranges::find(evaluations, viewport, &Evaluation::viewport);
        return found == evaluations.end() ? std::nullopt : std::optional<Evaluation&>{*found};
    }

    auto retire_slot() noexcept -> Protected_region::Retire_holder<List>& { return retire_node; }
};

struct State {
    Pool<Image> images;
    Pool<std::shared_ptr<List>> lists;
    Pool<std::unique_ptr<Host>> hosts;
    std::unique_ptr<CRhinoDisplayConduit> extents{};
    std::flat_map<ON_Arrowhead::arrow_type, double> arrowhead_bases{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

constexpr auto bytes_per_pixel(CRhinoDisplayEngine::PixelFormat format) noexcept -> std::size_t {
    switch (format) {
    case CRhinoDisplayEngine::PixelFormat::RGBA32F:
        return 16U;
    case CRhinoDisplayEngine::PixelFormat::RGBA16F:
        return 8U;
    case CRhinoDisplayEngine::PixelFormat::RGBA8:
    case CRhinoDisplayEngine::PixelFormat::BGRA8:
        return 4U;
    }
    unreachable_enumerator();
}

auto light_list_of(const ON_SimpleArray<ON_Geometry*>& geometry) -> std::expected<std::vector<ON_Light>, Refusal>;

auto push(CRhinoDisplayPipeline& pipeline,
          std::optional<const ON_Viewport&> projection,
          std::optional<std::span<const ON_Light>> lights,
          bool clears_depth,
          bool saves_back_buffer = false,
          bool disables_color_write = false) -> std::expected<Pushed, Refusal>;

auto restore(CRhinoDisplayPipeline& pipeline, const Pushed& pushed) -> void;

auto draw(Svg& svg, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto draw(Image& image, CRhinoDisplayPipeline& pipeline, const rasm_rhino_viewport_rectangle& destination) -> std::expected<void, Refusal>;

auto release(State& state, rasm_rhino_handle handle) -> std::expected<void, Refusal>;

}
