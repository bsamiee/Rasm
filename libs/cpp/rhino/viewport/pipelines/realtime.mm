#include "rhino/viewport/pipelines/realtime.h"

#include <algorithm>
#include <atomic>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstdint>
#include <ctime>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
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

// --- [SERVICES] ------------------------------------------------------------------------

class Realtime_engine final : public RhRdk::Realtime::DisplayMode {
public:
    struct Facts {
        ON_UUID id;
        ON_wString name;
        std::weak_ptr<Realtime_mode> live;
        bool fast_draw;
        bool capture_progress;
    };

    Realtime_engine(const CRhinoDisplayPipeline& pipeline, Facts facts, std::uint32_t instance)
        : DisplayMode{pipeline}, facts_{std::move(facts)}, instance_{instance} {}

    auto instance() const noexcept -> std::uint32_t { return instance_; }

    auto show(rasm_rhino_realtime_state stated, ON_wString status) -> void {
        stated.status = {};
        gate_.run([&] {
            state_ = stated;
            status_ = std::move(status);
        });
        SignalUpdate();
    }

    // --- [RENDERER]

    auto ClassId() const -> const UUID& override { return facts_.id; }

    auto StartRenderer(const ON_2iSize& size, const CRhinoDoc& document, const ON_3dmView& view, const ON_Viewport& viewport, const DisplayMode*) -> bool override {
        return values::contain(false, [&] {
            window_.reset(IRhRdkRenderWindow::New(document, view));
            gate_.run([this] { started_ = std::chrono::system_clock::now(); });
            const auto* const attributes = values::borrowed(CRhinoDisplayPipeline::FromRuntimeSerialNumber(PipelineRuntimeSerialNumber()))
                                               .transform([](const CRhinoDisplayPipeline& pipeline) static { return pipeline.DisplayAttrs(); })
                                               .value_or(nullptr);
            return window_ != nullptr && window_->SetSize(size) && raise(rasm_rhino_realtime_event_kind_start, [&](rasm_rhino_realtime_event& event) {
                event.window = window_.get();
                event.view = &view;
                event.viewport = &viewport;
                event.attributes = attributes;
                event.document = document.RuntimeSerialNumber();
                event.width = size.cx;
                event.height = size.cy;
            });
        });
    }

    auto OnRenderSizeChanged(const ON_2iSize& size) -> bool override {
        return values::contain(false, [&] {
            return window_ != nullptr && window_->SetSize(size) && raise(rasm_rhino_realtime_event_kind_resize, [&size](rasm_rhino_realtime_event& event) {
                event.width = size.cx;
                event.height = size.cy;
            });
        });
    }

    auto ShutdownRenderer() -> void override {
        raise(rasm_rhino_realtime_event_kind_stop, [](const rasm_rhino_realtime_event&) static {});
        window_.reset();
    }

    auto RendererIsAvailable() const -> bool override { return !facts_.live.expired(); }

    auto CreateWorld(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes) -> void override {
        raise(rasm_rhino_realtime_event_kind_settings, [&](rasm_rhino_realtime_event& event) {
            event.view = &view;
            event.attributes = &attributes;
            event.document = document.RuntimeSerialNumber();
        });
    }

    auto UseFastDraw() -> bool override { return facts_.fast_draw; }

    auto ShowCaptureProgress() const -> bool override { return facts_.capture_progress; }

    // --- [STATE]

    auto LastRenderedPass() const -> int override { return stated<&rasm_rhino_realtime_state::pass>(); }

    auto Progress() const -> double override { return stated<&rasm_rhino_realtime_state::progress>(); }

    auto IsRendererStarted() const -> bool override { return stated<&rasm_rhino_realtime_state::started>(); }

    auto IsCompleted() const -> bool override { return stated<&rasm_rhino_realtime_state::completed>(); }

    auto IsFrameBufferAvailable(const ON_3dmView&) const -> bool override { return stated<&rasm_rhino_realtime_state::frame_available>(); }

    auto HUDCallbacks() const -> const IHUDCallbacks* override { return &hud_; }

    // --- [FRAMES]

    auto DrawOrLockRendererFrameBuffer(const FRAME_BUFFER_INFO_INPUTS& input, FRAME_BUFFER_INFO_OUTPUTS& outputs) -> bool override {
        return values::contain(false, [&] {
            return window_ != nullptr && DrawOrLockRendererFrameBufferImpl(*this, *window_, input, outputs)
                   && raise(rasm_rhino_realtime_event_kind_frame_buffer, [&input](rasm_rhino_realtime_event& event) { event.pipeline = input.pipeline; });
        });
    }

    auto UnlockRendererFrameBuffer() -> void override {
        std::ranges::for_each(values::borrowed(window_.get()), [this](IRhRdkRenderWindow& held) { UnlockRendererFrameBufferImpl(*this, held); });
    }

    auto PushDynamicMeshes() -> void override {
        raise(rasm_rhino_realtime_event_kind_dynamic_meshes, [](const rasm_rhino_realtime_event&) static {});
        DisplayMode::PushDynamicMeshes();
    }

    auto UpdateDynamicMesh(const ON_Mesh& mesh, const ON_Material& material) -> void override {
        raise(rasm_rhino_realtime_event_kind_dynamic_mesh, [&](rasm_rhino_realtime_event& event) {
            event.mesh = &mesh;
            event.material = &material;
        });
        DisplayMode::UpdateDynamicMesh(mesh, material);
    }

private:
    class Hud final : public IHUDCallbacks3 {
    public:
        explicit Hud(const Realtime_engine& engine [[clang::lifetimebound]]) noexcept
            : engine_{engine} {}

        auto ProductName() const -> ON_wString override { return engine_.get().facts_.name; }

        auto CustomStatusText() const -> ON_wString override {
            const Realtime_engine& engine = engine_;
            return engine.gate_.run([&engine] { return engine.status_; });
        }

        auto MaximumPasses() const -> int override { return engine_.get().stated<&rasm_rhino_realtime_state::maximum_passes>(); }

        auto LastRenderedPass() const -> int override { return engine_.get().LastRenderedPass(); }

        auto RendererPaused() const -> bool override { return engine_.get().stated<&rasm_rhino_realtime_state::paused>(); }

        auto RendererLocked() const -> bool override { return engine_.get().stated<&rasm_rhino_realtime_state::locked>(); }

        auto PostEffectsOn() const -> bool override { return engine_.get().stated<&rasm_rhino_realtime_state::post_effects>(); }

        auto RenderStartTime() const -> time_t override { return std::chrono::system_clock::to_time_t(engine_.get().started()); }

        auto RenderStartTimeInMilliseconds() const -> ON__UINT64 override {
            return static_cast<ON__UINT64>(std::chrono::duration_cast<std::chrono::milliseconds>(engine_.get().started().time_since_epoch()).count());
        }

        auto Show() const -> bool override { return true; }

        auto ShowControls() const -> bool override { return true; }

        auto ShowPasses() const -> bool override { return true; }

        auto ShowMaximumPasses() const -> bool override { return MaximumPasses() > 0; }

        auto ShowCustomStatusText() const -> bool override { return CustomStatusText().IsNotEmpty(); }

        auto ShowPostEffectsOnControl() const -> bool override { return true; }

        auto AllowMaximumPassesEdit() const -> bool override { return true; }

        auto SetMaximumPasses(int passes) const -> void override {
            engine_.get().raise(rasm_rhino_realtime_event_kind_maximum_passes, [passes](rasm_rhino_realtime_event& event) { event.maximum_passes = passes; });
        }

        auto SetPaused(bool paused) const -> void override { press(paused ? StatusBarComponent::Pause : StatusBarComponent::Play, MouseClickType::LeftClick); }

        auto SetLocked(bool locked) const -> void override { press(locked ? StatusBarComponent::Lock : StatusBarComponent::Unlock, MouseClickType::LeftClick); }

        auto SetPostEffectsOn(bool shown) const -> void override { press(shown ? StatusBarComponent::PostEffectsOn : StatusBarComponent::PostEffectsOff, MouseClickType::LeftClick); }

        auto OnStatusBarMouseEvent(StatusBarComponent component, MouseClickType click, int) const -> void override { press(component, click); }

        auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    private:
        auto press(StatusBarComponent component, MouseClickType click) const -> void {
            engine_.get().raise(rasm_rhino_realtime_event_kind_status_bar, [component, click](rasm_rhino_realtime_event& event) {
                event.component = static_cast<std::uint32_t>(component);
                event.click = static_cast<std::uint32_t>(click);
            });
        }

        std::reference_wrapper<const Realtime_engine> engine_;
    };

    auto OnPreDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        raise(rasm_rhino_realtime_event_kind_before_objects, [&pipeline](rasm_rhino_realtime_event& event) { event.pipeline = &pipeline; });
        DisplayMode::OnPreDrawObjects(pipeline);
    }

    auto OnPostDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        raise(rasm_rhino_realtime_event_kind_after_objects, [&pipeline](rasm_rhino_realtime_event& event) { event.pipeline = &pipeline; });
        DisplayMode::OnPostDrawObjects(pipeline);
    }

    template <auto Member>
    auto stated() const {
        return gate_.run([this] { return state_.*Member; });
    }

    auto started() const -> std::chrono::system_clock::time_point {
        return gate_.run([this] { return started_; });
    }

    auto raise(rasm_rhino_realtime_event_kind kind, std::invocable<rasm_rhino_realtime_event&> auto fill) const noexcept -> bool {
        return values::contain(false, [&] {
            rasm_rhino_realtime_event event{
                .pipeline = nullptr,
                .window = nullptr,
                .view = nullptr,
                .viewport = nullptr,
                .attributes = nullptr,
                .mesh = nullptr,
                .material = nullptr,
                .document = 0U,
                .instance = instance_,
                .width = 0,
                .height = 0,
                .maximum_passes = 0,
                .component = 0U,
                .click = 0U,
                .kind = kind
            };
            std::invoke(fill, event);
            const std::shared_ptr<Realtime_mode> live = facts_.live.lock();
            return live != nullptr && live->callbacks.ask(event).has_value();
        });
    }

    Facts facts_;
    std::uint32_t instance_;
    Hud hud_{*this};
    values::Unfair_lock gate_{};
    rasm_rhino_realtime_state state_{};
    ON_wString status_{};
    std::chrono::system_clock::time_point started_{};
    std::unique_ptr<IRhRdkRenderWindow> window_{};
};

namespace {

class Mode_factory final : public RhRdk::Realtime::DisplayMode::Factory {
public:
    explicit Mode_factory(Realtime_engine::Facts facts)
        : facts_{std::move(facts)} {}

    auto Name() const -> ON_wString override { return facts_.name; }

    auto ClassId() const -> const UUID& override { return facts_.id; }

    auto MakeDisplayEngine(const CRhinoDisplayPipeline& pipeline) const -> std::shared_ptr<RhRdk::Realtime::DisplayMode> override {
        return values::contain(nullptr, [&]() -> std::shared_ptr<RhRdk::Realtime::DisplayMode> {
            const auto engine = std::make_shared<Realtime_engine>(pipeline, facts_, next_.fetch_add(1U));
            const std::shared_ptr<Realtime_mode> live = facts_.live.lock();
            std::ranges::for_each(values::borrowed(live.get()), [&engine](Realtime_mode& mode) {
                mode.gate.run([&] {
                    std::erase_if(mode.engines, [](const auto& held) static { return held.second.expired(); });
                    mode.engines.insert_or_assign(engine->instance(), engine);
                });
            });
            return engine;
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    Realtime_engine::Facts facts_;
    mutable std::atomic<std::uint32_t> next_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto register_mode(State& state, const rasm_rhino_realtime_mode& mode, rasm_rhino_realtime_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    const ON_UUID id = std::bit_cast<ON_UUID>(mode.id);
    return values::require_callbacks(callbacks)
        .and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
        .and_then([&mode] { return values::wide_text(mode.name); })
        .and_then([&](const ON_wString& name) {
            return state.modes.add([&](rasm_rhino_handle) {
                auto held = std::make_shared<Realtime_mode>(values::Registration{callbacks});
                RhRdk::Realtime::DisplayMode::Factory::Register(
                    std::make_unique<Mode_factory>(Realtime_engine::Facts{.id = id, .name = name, .live = held, .fast_draw = mode.fast_draw, .capture_progress = mode.capture_progress}));
                held->callbacks.adopt();
                return held;
            });
        });
}

auto set_mode_state(State& state, rasm_rhino_handle mode, std::uint32_t instance, const rasm_rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<Realtime_mode>& held, ON_wString status) {
            const std::shared_ptr<Realtime_engine> engine = held->gate.run([&]() -> std::shared_ptr<Realtime_engine> {
                const auto found = held->engines.find(instance);
                return found == held->engines.end() ? nullptr : found->second.lock();
            });
            return values::present(engine.get(), values::Rhino_error::missing).transform([&](Realtime_engine& shown) { shown.show(stated, std::move(status)); });
        },
        state.modes.find(mode),
        values::wide_text(stated.status));
}

}
