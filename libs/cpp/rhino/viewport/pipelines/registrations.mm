#include "rhino/viewport/pipelines/registrations.h"

#include <boost/scope/scope_fail.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <format>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <string>
#include <utility>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/retirement.hpp"
#include "rhino/viewport/state.hpp"

namespace rhino::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr std::size_t slot_count{16U};

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    values::Unfair_lock gate{};
    const ON_ClassId* _Nullable identity{nullptr};
    std::weak_ptr<Pipeline> registered{};
};

// --- [SERVICES] ------------------------------------------------------------------------

[[clang::no_destroy]] constinit std::array<Slot, slot_count> slots{};

class Staged_pipeline final : public CRhinoDisplayPipeline {
public:
    explicit Staged_pipeline(std::size_t slot)
        : slot_{slots[slot]}, identity_{slots[slot].identity == nullptr ? ON_CLASS_RTTI(CRhinoDisplayPipeline) : *slots[slot].identity} {}

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    // --- [STAGES]

    auto InitFrameBuffer() -> bool override {
        return staged(rasm_rhino_pipeline_stages_frame_buffer, std::nullopt, [this] { return CRhinoDisplayPipeline::InitFrameBuffer(); });
    }

    auto CalcBoundingBox(ON_BoundingBox& box) -> bool override {
        return staged(rasm_rhino_pipeline_stages_bounding_box, std::optional<ON_BoundingBox&>{box}, [&] { return CRhinoDisplayPipeline::CalcBoundingBox(box); });
    }

    auto CalcClippingPlanes(ClippingInfo& clipping) -> bool override {
        return staged(rasm_rhino_pipeline_stages_clipping_planes, std::nullopt, [&] { return CRhinoDisplayPipeline::CalcClippingPlanes(clipping); });
    }

    auto SetupFrustum(const ClippingInfo& clipping) -> bool override {
        return staged(rasm_rhino_pipeline_stages_frustum, std::nullopt, [&] { return CRhinoDisplayPipeline::SetupFrustum(clipping); });
    }

    auto SetupLighting() -> bool override {
        return staged(rasm_rhino_pipeline_stages_lighting, std::nullopt, [this] { return CRhinoDisplayPipeline::SetupLighting(); });
    }

    auto DrawBackground() -> bool override {
        return staged(rasm_rhino_pipeline_stages_background, std::nullopt, [this] { return CRhinoDisplayPipeline::DrawBackground(); });
    }

    auto DrawMiddleground() -> bool override {
        return staged(rasm_rhino_pipeline_stages_middleground, std::nullopt, [this] { return CRhinoDisplayPipeline::DrawMiddleground(); });
    }

    auto DrawForeground() -> bool override {
        return staged(rasm_rhino_pipeline_stages_foreground, std::nullopt, [this] { return CRhinoDisplayPipeline::DrawForeground(); });
    }

    auto DrawOverlays() -> void override {
        staged(rasm_rhino_pipeline_stages_overlays, std::nullopt, [this] {
            CRhinoDisplayPipeline::DrawOverlays();
            return true;
        });
    }

    auto PostProcessFrameBuffer() -> bool override {
        return staged(rasm_rhino_pipeline_stages_post_process, std::nullopt, [this] { return CRhinoDisplayPipeline::PostProcessFrameBuffer(); });
    }

    auto ShowFrameBuffer(HDC context) -> bool override {
        return staged(rasm_rhino_pipeline_stages_show, std::nullopt, [&] { return CRhinoDisplayPipeline::ShowFrameBuffer(context); });
    }

private:
    auto staged(rasm_rhino_pipeline_stages stage, std::optional<ON_BoundingBox&> box, std::predicate auto base) noexcept -> bool {
        return values::contain(false, [&] {
            const std::shared_ptr<Pipeline> held = slot_.get().gate.run([this] { return slot_.get().registered.lock(); });
            const auto raise = [&](const Pipeline& live) {
                auto bounds = box.transform([](const ON_BoundingBox& stated) static { return std::bit_cast<rasm_rhino_bounding_box>(stated); });
                const auto answer =
                    live.callbacks.ask(rasm_rhino_pipeline_stage{.pipeline = static_cast<CRhinoDisplayPipeline*>(this), .bounds = bounds ? &*bounds : nullptr, .stage = stage, .reserved = 0U});
                std::ranges::for_each(box, [&bounds](ON_BoundingBox& stated) { stated = std::bit_cast<ON_BoundingBox>(*bounds); });
                return answer;
            };
            const auto flagged = [&](rasm_rhino_pipeline_stages Pipeline::* stages) { return held != nullptr && magic_enum::enum_flags_test((*held).*stages, stage); };
            const auto observer = flagged(&Pipeline::observed) ? std::optional<const Pipeline&>{*held} : std::nullopt;
            const auto observe = [&] {
                const bool drawn = std::invoke(base);
                std::ranges::for_each(observer, [&](const Pipeline& live) { return raise(live).has_value(); });
                return drawn;
            };
            return flagged(&Pipeline::replaced)
                       ? raise(*held)
                             .transform([] static { return true; })
                             .or_else([&](values::Rhino_error refusal) { return std::expected<bool, values::Rhino_error>{refusal != values::Rhino_error::declined && observe()}; })
                             .value_or(false)
                       : observe();
        });
    }

    std::reference_wrapper<Slot> slot_;
    std::reference_wrapper<const ON_ClassId> identity_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [CLASSES]

template <std::size_t Index>
auto create() noexcept -> ON_Object* _Nullable {
    return values::contain(nullptr, [] static -> ON_Object* { return std::make_unique<Staged_pipeline>(Index).release(); });
}

constexpr auto creators = []<std::size_t... Index>(std::index_sequence<Index...>) static { return std::array{&create<Index>...}; }(std::make_index_sequence<slot_count>{});

auto reset_pipelines() -> void {
    ON_SimpleArray<unsigned int> open;
    CRhinoDoc::GetDocList(open);
    std::ranges::for_each(open,
        [](unsigned int serial) static { std::ranges::for_each(values::borrowed(CRhinoDoc::FromRuntimeSerialNumber(serial)), [](CRhinoDoc& document) static { document.ResetViewPipelines(); }); });
}

auto identity_of(Slot& slot, std::size_t index, const ON_UUID& id) -> const ON_ClassId& {
    const auto claim = [&]() -> const ON_ClassId& {
        const ON_ClassId& base = ON_CLASS_RTTI(CRhinoDisplayPipeline);
        ON_String text;
        const std::string name = std::format("{} {}", base.ClassName(), ON_UuidToString(id, text));
        const ON_ClassId& made = values::Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(name.c_str(), base.ClassName(), creators[index], ON_UuidToString(id, text));
        slot.identity = &made;
        return made;
    };
    return slot.identity == nullptr ? claim() : *slot.identity;
}

}

// --- [REGISTRATIONS]

Pipeline::~Pipeline() {
    values::contain([this] {
        UnregisterDisplayPipeline(&identity.get());
        reset_pipelines();
    });
}

auto register_pipeline(State& state, const rasm_rhino_pipeline& pipeline, rasm_rhino_pipeline_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    const ON_UUID id = std::bit_cast<ON_UUID>(pipeline.id);
    const auto slot = std::ranges::find(slots, ON_ClassId::ClassId(id), &Slot::identity);
    const auto vacant = [&] { return slot->gate.run([&] { return slot->registered.expired(); }); };
    return values::build_from(
        [&](const ON_wString& name, rasm_rhino_pipeline_stages replaced, rasm_rhino_pipeline_stages observed) {
            return state.pipelines.add([&](rasm_rhino_handle) {
                const ON_ClassId& identity = identity_of(*slot, static_cast<std::size_t>(std::ranges::distance(slots.begin(), slot)), id);
                return values::require(RegisterDisplayPipeline(&identity, id, name, pipeline.wireframe, pipeline.shaded), values::Rhino_error::declined).transform([&] {
                    const auto unregistered = boost::scope::make_scope_fail([&identity] noexcept { UnregisterDisplayPipeline(&identity); });
                    auto held = std::make_shared<Pipeline>(values::Registration{callbacks}, identity, replaced, observed);
                    held->callbacks.adopt();
                    slot->gate.run([&] { slot->registered = held; });
                    reset_pipelines();
                    return held;
                });
            });
        },
        values::require_callbacks(callbacks)
            .and_then([&] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
            .and_then([&] { return values::require(slot != slots.end(), values::Rhino_error::out_of_memory); })
            .and_then([&] { return values::require(vacant(), values::Rhino_error::declined); })
            .and_then([&] { return values::wide_text(pipeline.name); }),
        values::flag_set_of(pipeline.replaced),
        values::flag_set_of(pipeline.observed));
}

}
