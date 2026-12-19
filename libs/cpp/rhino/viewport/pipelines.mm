#include "rhino/viewport/pipelines.h"

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_success.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <rhinoSdkChannelAttributes.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <format>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t slot_count{16U};

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    values::Unfair_lock gate{};
    std::optional<const ON_ClassId&> identity{};
    std::weak_ptr<Pipeline> registered{};

    [[clang::no_destroy]] static constinit std::array<Slot, slot_count> table;
};

// --- [SERVICES] ------------------------------------------------------------------------

constinit std::array<Slot, slot_count> Slot::table{};

class Staged_pipeline final : public CRhinoDisplayPipeline_OGL {
public:
    explicit Staged_pipeline(Slot& slot [[clang::lifetimebound]]) noexcept
        : slot_{slot} {}

    auto ClassId() const -> const ON_ClassId* override {
        const auto identity = slot_.get().gate.run([this] { return slot_.get().identity; });
        return identity ? &*identity : nullptr;
    }

    // --- [STAGES]

    auto InitFrameBuffer() -> bool override {
        return staged(rhino_pipeline_stage_flags_frame_buffer, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::InitFrameBuffer(); });
    }

    auto CalcBoundingBox(ON_BoundingBox& box) -> bool override {
        return staged(rhino_pipeline_stage_flags_bounding_box, std::optional<ON_BoundingBox&>{box}, [&] { return CRhinoDisplayPipeline_OGL::CalcBoundingBox(box); });
    }

    auto CalcClippingPlanes(ClippingInfo& clipping) -> bool override {
        return staged(rhino_pipeline_stage_flags_clipping_planes, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::CalcClippingPlanes(clipping); });
    }

    auto SetupFrustum(const ClippingInfo& clipping) -> bool override {
        return staged(rhino_pipeline_stage_flags_frustum, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::SetupFrustum(clipping); });
    }

    auto SetupLighting() -> bool override {
        return staged(rhino_pipeline_stage_flags_lighting, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::SetupLighting(); });
    }

    auto DrawBackground() -> bool override {
        return staged(rhino_pipeline_stage_flags_background, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawBackground(); });
    }

    auto DrawMiddleground() -> bool override {
        return staged(rhino_pipeline_stage_flags_middleground, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawMiddleground(); });
    }

    auto DrawForeground() -> bool override {
        return staged(rhino_pipeline_stage_flags_foreground, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawForeground(); });
    }

    auto DrawOverlays() -> void override {
        staged(rhino_pipeline_stage_flags_overlays, std::nullopt, [this] { CRhinoDisplayPipeline_OGL::DrawOverlays(); });
    }

    auto PostProcessFrameBuffer() -> bool override {
        return staged(rhino_pipeline_stage_flags_post_process, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::PostProcessFrameBuffer(); });
    }

    auto ShowFrameBuffer(HDC context) -> bool override {
        return staged(rhino_pipeline_stage_flags_show, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::ShowFrameBuffer(context); });
    }

private:
    template <std::invocable Base, typename Result = std::invoke_result_t<Base&>>
        requires values::One_of<Result, bool, void>
    auto staged(rhino_pipeline_stage_flags stage, std::optional<ON_BoundingBox&> box, Base base) noexcept -> Result {
        return values::contain([] static { return Result(); },
            [&] -> Result {
                const std::shared_ptr<Pipeline> held = slot_.get().gate.run([this] { return slot_.get().registered.lock(); });
                const auto dispatch = [&](const Pipeline& live) {
                    auto bounds = box.transform([](const ON_BoundingBox& stated) static { return std::bit_cast<rhino_bounding_box>(stated); });
                    return live.callbacks.ask(rhino_pipeline_stage{.pipeline = static_cast<CRhinoDisplayPipeline*>(this), .bounds = bounds ? &*bounds : nullptr, .stage = stage, .reserved = 0U})
                        .transform([&] { std::ranges::for_each(box, [&bounds](ON_BoundingBox& stated) { stated = std::bit_cast<ON_BoundingBox>(*bounds); }); });
                };
                const auto flagged = [&](rhino_pipeline_stage_flags Pipeline::* stages) { return held != nullptr && magic_enum::enum_flags_test((*held).*stages, stage); };
                const auto observe = [&] -> Result {
                    const auto observed = boost::scope::make_scope_success([&] { std::invoke_r<void>(dispatch, *held); }, flagged(&Pipeline::observed));
                    return std::invoke(base);
                };
                return flagged(&Pipeline::replaced) ? static_cast<Result>(dispatch(*held).has_value()) : observe();
            });
    }

    std::reference_wrapper<Slot> slot_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [REGISTRATIONS]

template <std::size_t Index>
auto create() noexcept -> ON_Object* _Nullable {
    return values::contain(nullptr, [] static -> ON_Object* { return std::make_unique<Staged_pipeline>(Slot::table[Index]).release(); });
}

constexpr auto creators = []<std::size_t... Index>(std::index_sequence<Index...>) static { return std::array{&create<Index>...}; }(std::make_index_sequence<slot_count>{});

constexpr auto reset_views = [](CRhinoDoc& document) static { document.ResetViewPipelines(); };

auto reset_pipelines() -> void {
    ON_SimpleArray<unsigned int> open;
    CRhinoDoc::GetDocList(open);
    std::ranges::for_each(open, [](unsigned int serial) static { std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)), reset_views); });
}

auto identity_of(Slot& slot, std::size_t index, const ON_UUID& id) -> const ON_ClassId& {
    const auto claim = [&] -> const ON_ClassId& {
        ON_String text;
        const std::string name = std::format("{} {}", ON_CLASS_RTTI(CRhinoDisplayPipeline_OGL).ClassName(), ON_UuidToString(id, text));
        const ON_ClassId& registered =
            values::Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(name.c_str(), ON_CLASS_RTTI(CRhinoDisplayPipeline_OGL).ClassName(), creators[index], text.Array());
        slot.gate.run([&] { slot.identity = registered; });
        return registered;
    };
    const auto identity = slot.gate.run([&] { return slot.identity; });
    return identity ? *identity : claim();
}

}

// --- [REGISTRATIONS]

Frame_start::Frame_start(rhino_frame_start_callbacks callbacks)
    : CRhinoDisplayConduit{CSupportChannels::SC_INITFRAMEBUFFER}, registration{callbacks} {}

Frame_start::~Frame_start() {
    values::contain([this] { Disable(); });
}

auto Frame_start::ExecConduit(CRhinoDisplayPipeline& pipeline, UINT, bool&) -> bool {
    const values::Protected_region region;
    values::contain([&] {
        const auto fill_of = [this](const CRhinoViewport& shown) {
            rhino_frame_fill fill{};
            const rhino_frame_start frame{
                .viewport = std::bit_cast<rhino_uuid>(shown.ViewportId()),
                .fill = &fill,
                .document = values::borrowed(shown.ParentView()).transform([](const CRhinoView& view) static { return CRhinoDoc::RuntimeSerialNumber(view.GetDocument()); }).value_or(0U),
                .page_space = shown.View().m_view_type == ON::page_view_type,
                .reserved = {}
            };
            return registration.ask(frame) && fill.set ? std::optional{fill} : std::nullopt;
        };
        const auto channel = values::borrowed(m_pChannelAttrs);
        const auto viewport = channel && live.load(std::memory_order_acquire) ? values::borrowed(pipeline.GetRhinoVP()) : std::nullopt;
        std::ranges::for_each(viewport.and_then(fill_of), [&channel](const rhino_frame_fill& fill) {
            channel->m_eFrameBufferFillMode = FBFM_GRADIENT_4_COLOR;
            channel->m_GradTopLeft = values::color_of(fill.top_left);
            channel->m_GradBotLeft = values::color_of(fill.bottom_left);
            channel->m_GradTopRight = values::color_of(fill.top_right);
            channel->m_GradBotRight = values::color_of(fill.bottom_right);
        });
    });
    return true;
}

auto add_frame_start(Displays& displays, rhino_frame_start_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    return values::require_callbacks(callbacks).and_then([&] {
        return displays.frame_starts.add([&](rhino_handle) {
            auto conduit = std::make_shared<Frame_start>(callbacks);
            conduit->Enable();
            return values::require(conduit->IsEnabled(), values::Rhino_error::declined).transform([&] {
                conduit->registration.adopt();
                return std::move(conduit);
            });
        });
    });
}

Pipeline::~Pipeline() {
    values::contain([this] {
        UnregisterDisplayPipeline(&identity.get());
        reset_pipelines();
    });
}

auto register_pipeline(Displays& displays, const rhino_pipeline& pipeline, rhino_pipeline_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(pipeline.id);
    const ON_ClassId* const existing = ON_ClassId::ClassId(id);
    const auto slot = std::ranges::find_if(Slot::table, [existing](const Slot& held) { return held.gate.run([&] { return held.identity ? &*held.identity == existing : existing == nullptr; }); });
    const auto vacant = [&] { return slot->gate.run([&] { return slot->registered.expired(); }); };
    return values::build_from(
        [&](const ON_wString& name, rhino_pipeline_stage_flags replaced, rhino_pipeline_stage_flags observed) {
            return displays.pipelines.add([&](rhino_handle) {
                const ON_ClassId& identity = identity_of(*slot, static_cast<std::size_t>(std::ranges::distance(Slot::table.begin(), slot)), id);
                return values::require(RegisterDisplayPipeline(&identity, id, name, pipeline.wireframe, pipeline.shaded), values::Rhino_error::declined).transform([&] {
                    auto unregister = boost::scope::make_scope_exit([&identity] noexcept { values::contain([&identity] { UnregisterDisplayPipeline(&identity); }); });
                    auto held = std::make_shared<Pipeline>(values::Registration{callbacks}, identity, replaced, observed);
                    unregister.set_active(false);
                    slot->gate.run([&] { slot->registered = held; });
                    reset_pipelines();
                    held->callbacks.adopt();
                    return held;
                });
            });
        },
        values::require_callbacks(callbacks)
            .and_then([&] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
            .and_then([&] { return values::require(slot != Slot::table.end(), existing == nullptr ? values::Rhino_error::out_of_memory : values::Rhino_error::declined); })
            .and_then([&] { return values::require(vacant(), values::Rhino_error::declined); })
            .and_then([&] { return values::terminated_text(pipeline.name); }),
        values::flag_set_of(pipeline.replaced),
        values::flag_set_of(pipeline.observed));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_display_pipeline_require(rhino_uuid pipeline) noexcept {
    return values::boundary([pipeline] {
        return values::require_main_thread().and_then([pipeline] {
            RegisteredPipeline found{};
            return values::require(FindRegisteredPipeline(std::bit_cast<ON_UUID>(pipeline), found), values::Rhino_error::missing);
        });
    });
}

extern "C" rhino_status rhino_display_pipelines_reset(uint32_t document) noexcept {
    return values::boundary([document] { return values::require_main_thread().and_then([document] { return values::document_of(document); }).transform(reset_views); });
}

}
