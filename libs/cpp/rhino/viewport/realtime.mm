#include "rhino/viewport/realtime.h"

#include <magic_enum/magic_enum_flags.hpp>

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
#include <mutex>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/render/state.hpp"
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

// --- [MODELS] --------------------------------------------------------------------------

struct Mode_class {
    values::Unfair_lock gate{};
    std::weak_ptr<Realtime_mode> live{};
    ON_wString name{};
    std::once_flag registered{};
};

}

// --- [SERVICES] ------------------------------------------------------------------------

class Realtime_engine final : public RhRdk::Realtime::DisplayMode {
public:
    Realtime_engine(const CRhinoDisplayPipeline& pipeline, const ON_UUID& id, std::shared_ptr<const Mode_class> named, std::weak_ptr<Realtime_mode> mode, std::uint32_t instance)
        : DisplayMode{pipeline}, id_{id}, class_{std::move(named)}, mode_{std::move(mode)}, instance_{instance} {}

    ~Realtime_engine() override;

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

    auto ClassId() const -> const UUID& override { return id_; }

    auto StartRenderer(const ON_2iSize& size, const CRhinoDoc& document, const ON_3dmView& view, const ON_Viewport& viewport, const DisplayMode*) -> bool override {
        const auto started = std::chrono::system_clock::now();
        return values::contain(false, [&] {
            dispose();
            session_ = values::borrowed(RhRdkNewRenderSession(document, id_)).transform([](const IRhRdkRenderSession& opened) static { return opened.RenderSessionId(); }).value_or(ON_nil_uuid);
            gate_.run([this, started] { started_ = started; });
            const auto attributes = values::borrowed(CRhinoDisplayPipeline::FromRuntimeSerialNumber(PipelineRuntimeSerialNumber())).and_then([](const CRhinoDisplayPipeline& pipeline) static {
                return values::borrowed(pipeline.DisplayAttrs());
            });
            const bool sized = values::borrowed(window())
                                   .transform([&](IRhRdkRenderWindow& shown) {
                                       shown.SetView(view);
                                       return shown.SetSize(size);
                                   })
                                   .value_or(false);
            return sized && raise(rasm_rhino_realtime_event_kind_start, [&](rasm_rhino_realtime_event& event) {
                event.session = std::bit_cast<rasm_rhino_uuid>(session_);
                event.view = &view;
                event.viewport = &viewport;
                event.mode = std::bit_cast<rasm_rhino_uuid>(attributes.transform([](const CDisplayPipelineAttributes& held) static { return held.Id(); }).value_or(ON_nil_uuid));
                event.document = document.RuntimeSerialNumber();
                event.width = size.cx;
                event.height = size.cy;
            });
        });
    }

    auto OnRenderSizeChanged(const ON_2iSize& size) -> bool override {
        return values::contain(false, [&] {
            return values::borrowed(window()).transform([&size](IRhRdkRenderWindow& shown) { return shown.SetSize(size); }).value_or(false)
                   && raise(rasm_rhino_realtime_event_kind_resize, [&size](rasm_rhino_realtime_event& event) {
                event.width = size.cx;
                event.height = size.cy;
            });
        });
    }

    auto ShutdownRenderer() -> void override {
        notify(rasm_rhino_realtime_event_kind_stop, [](rasm_rhino_realtime_event&) static {});
        dispose();
    }

    auto RendererIsAvailable() const -> bool override { return !mode_.expired(); }

    auto CreateWorld(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes) -> void override {
        notify(rasm_rhino_realtime_event_kind_settings, [&](rasm_rhino_realtime_event& event) {
            event.view = &view;
            event.mode = std::bit_cast<rasm_rhino_uuid>(attributes.Id());
            event.document = document.RuntimeSerialNumber();
        });
    }

    auto OnDisplayPipelineSettingsChanged(const CDisplayPipelineAttributes& attributes) -> void override {
        DisplayMode::OnDisplayPipelineSettingsChanged(attributes);
        notify(rasm_rhino_realtime_event_kind_settings, [&attributes](rasm_rhino_realtime_event& event) { event.mode = std::bit_cast<rasm_rhino_uuid>(attributes.Id()); });
    }

    auto UseFastDraw() -> bool override { return holds(&Realtime_mode::fast_draw); }

    auto ShowCaptureProgress() const -> bool override { return holds(&Realtime_mode::capture_progress); }

    auto EVF(const wchar_t* function, void* data) -> void* override { return function != nullptr && std::wstring_view{function} == L"RenderWindow" ? static_cast<void*>(window()) : DisplayMode::EVF(function, data); }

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
            return values::borrowed(window())
                .transform([&](IRhRdkRenderWindow& shown) {
                    return raise(rasm_rhino_realtime_event_kind_frame_buffer, [&input](rasm_rhino_realtime_event& event) { event.pipeline = input.pipeline; })
                           && DrawOrLockRendererFrameBufferImpl(*this, shown, input, outputs);
                })
                .value_or(false);
        });
    }

    auto UnlockRendererFrameBuffer() -> void override {
        std::ranges::for_each(values::borrowed(window()), [this](IRhRdkRenderWindow& held) { UnlockRendererFrameBufferImpl(*this, held); });
    }

    auto PushDynamicMeshes() -> void override {
        DisplayMode::PushDynamicMeshes();
        notify(rasm_rhino_realtime_event_kind_dynamic_meshes, [](rasm_rhino_realtime_event&) static {});
    }

    auto UpdateDynamicMesh(const ON_Mesh& mesh, const ON_Material& material) -> void override {
        DisplayMode::UpdateDynamicMesh(mesh, material);
        notify(rasm_rhino_realtime_event_kind_dynamic_mesh, [&](rasm_rhino_realtime_event& event) {
            event.mesh = &mesh;
            event.material = &material;
        });
    }

protected:
    auto OnPreDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPreDrawObjects(pipeline);
        notify(rasm_rhino_realtime_event_kind_before_objects, [&pipeline](rasm_rhino_realtime_event& event) { event.pipeline = &pipeline; });
    }

    auto OnPostDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPostDrawObjects(pipeline);
        notify(rasm_rhino_realtime_event_kind_after_objects, [&pipeline](rasm_rhino_realtime_event& event) { event.pipeline = &pipeline; });
    }

private:
    class Hud final : public IHUDCallbacks3 {
    public:
        explicit Hud(const Realtime_engine& engine [[clang::lifetimebound]]) noexcept
            : engine_{engine} {}

        ~Hud() override;
        Hud(Hud&&) = delete("the engine hands Rhino this HUD's address");
        auto operator=(Hud&&) -> Hud& = delete("the engine hands Rhino this HUD's address");

        auto ProductName() const -> ON_wString override {
            const Mode_class& named = *engine_.get().class_;
            return named.gate.run([&named] { return named.name; });
        }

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

        auto Show() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_shown); }

        auto ShowControls() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_controls); }

        auto ShowPasses() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_passes); }

        auto ShowMaximumPasses() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_maximum_passes); }

        auto AllowMaximumPassesEdit() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_maximum_passes_edit); }

        auto ShowCustomStatusText() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_status_text); }

        auto ShowPostEffectsOnControl() const -> bool override { return shows(rasm_rhino_realtime_hud_flags_post_effects); }

        auto SetMaximumPasses(int passes) const -> void override {
            engine_.get().notify(rasm_rhino_realtime_event_kind_maximum_passes, [passes](rasm_rhino_realtime_event& event) { event.maximum_passes = passes; });
        }

        auto SetPaused(bool paused) const -> void override { request(rasm_rhino_realtime_event_kind_paused, paused); }

        auto SetLocked(bool locked) const -> void override { request(rasm_rhino_realtime_event_kind_locked, locked); }

        auto SetPostEffectsOn(bool shown) const -> void override { request(rasm_rhino_realtime_event_kind_post_effects, shown); }

        auto OnStatusBarMouseEvent(StatusBarComponent component, MouseClickType click, int) const -> void override {
            engine_.get().notify(rasm_rhino_realtime_event_kind_status_bar, [component, click](rasm_rhino_realtime_event& event) {
                event.component = static_cast<std::uint32_t>(std::to_underlying(component));
                event.click = static_cast<std::uint32_t>(std::to_underlying(click));
            });
        }

        auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    private:
        auto shows(rasm_rhino_realtime_hud_flags flag) const -> bool {
            return engine_.get().holds([flag](const Realtime_mode& mode) { return magic_enum::enum_flags_test(mode.hud, flag); });
        }

        auto request(rasm_rhino_realtime_event_kind kind, bool enabled) const -> void {
            engine_.get().notify(kind, [enabled](rasm_rhino_realtime_event& event) { event.enabled = enabled; });
        }

        std::reference_wrapper<const Realtime_engine> engine_;
    };

    auto window() const -> IRhRdkRenderWindow* _Nullable { return ON_UuidIsNil(session_) ? nullptr : RhRdkFindRenderWindow(session_); }

    auto dispose() -> void {
        std::ranges::for_each(values::borrowed(RhRdkFindRenderSession(std::exchange(session_, ON_nil_uuid))), [](IRhRdkRenderSession& held) static { held.Dispose(); });
    }

    template <auto Member>
    auto stated() const -> std::remove_cvref_t<std::invoke_result_t<decltype(Member), const rasm_rhino_realtime_state&>> {
        return gate_.run([this] { return state_.*Member; });
    }

    auto started() const -> std::chrono::system_clock::time_point {
        return gate_.run([this] { return started_; });
    }

    auto holds(std::predicate<const Realtime_mode&> auto test) const -> bool {
        const std::shared_ptr<const Realtime_mode> live = mode_.lock();
        return live != nullptr && std::invoke(test, *live);
    }

    auto event_of(rasm_rhino_realtime_event_kind kind, std::invocable<rasm_rhino_realtime_event&> auto fill) const -> rasm_rhino_realtime_event {
        rasm_rhino_realtime_event event{
            .pipeline = nullptr,
            .view = nullptr,
            .viewport = nullptr,
            .mesh = nullptr,
            .material = nullptr,
            .session = std::bit_cast<rasm_rhino_uuid>(ON_nil_uuid),
            .mode = std::bit_cast<rasm_rhino_uuid>(ON_nil_uuid),
            .document = 0U,
            .instance = instance_,
            .width = 0,
            .height = 0,
            .maximum_passes = 0,
            .component = 0U,
            .click = 0U,
            .kind = kind,
            .enabled = false,
            .reserved = {}
        };
        std::invoke(fill, event);
        return event;
    }

    auto raise(rasm_rhino_realtime_event_kind kind, std::invocable<rasm_rhino_realtime_event&> auto fill) const noexcept -> bool {
        return values::contain(false, [&] {
            const std::shared_ptr<const Realtime_mode> live = mode_.lock();
            return live != nullptr && live->callbacks.ask(event_of(kind, fill)).has_value();
        });
    }

    auto notify(rasm_rhino_realtime_event_kind kind, std::invocable<rasm_rhino_realtime_event&> auto fill) const noexcept -> void {
        values::contain([&] {
            const std::shared_ptr<const Realtime_mode> live = mode_.lock();
            std::ranges::for_each(values::borrowed(live.get()), [&](const Realtime_mode& held) { held.callbacks.notify(event_of(kind, fill)); });
        });
    }

    ON_UUID id_;
    std::shared_ptr<const Mode_class> class_;
    std::weak_ptr<Realtime_mode> mode_;
    std::uint32_t instance_;
    Hud hud_{*this};
    values::Unfair_lock gate_{};
    rasm_rhino_realtime_state state_{};
    ON_wString status_{};
    std::chrono::system_clock::time_point started_{};
    ON_UUID session_{ON_nil_uuid};
};

Realtime_engine::~Realtime_engine() {
    values::contain([this] { dispose(); });
}

Realtime_engine::Hud::~Hud() = default;

namespace {

class Mode_factory final : public RhRdk::Realtime::DisplayMode::Factory {
public:
    Mode_factory(const ON_UUID& id, std::shared_ptr<Mode_class> named) noexcept
        : id_{id}, class_{std::move(named)} {}

    auto Name() const -> ON_wString override {
        return class_->gate.run([this] { return class_->name; });
    }

    auto ClassId() const -> const UUID& override { return id_; }

    auto MakeDisplayEngine(const CRhinoDisplayPipeline& pipeline) const -> std::shared_ptr<RhRdk::Realtime::DisplayMode> override {
        return values::contain(nullptr, [&] -> std::shared_ptr<RhRdk::Realtime::DisplayMode> {
            const std::shared_ptr<Realtime_mode> live = class_->gate.run([this] { return class_->live.lock(); });
            const auto engine = std::make_shared<Realtime_engine>(pipeline, id_, class_, live, next_.fetch_add(1U, std::memory_order_relaxed));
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
    ON_UUID id_;
    std::shared_ptr<Mode_class> class_;
    mutable std::atomic<std::uint32_t> next_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto register_mode(State& state, const rasm_rhino_realtime_mode& mode, rasm_rhino_realtime_callbacks callbacks) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(mode.id);
    return values::build_from(
        [&](const ON_wString& name, rasm_rhino_realtime_hud_flags hud) {
            const std::shared_ptr<Mode_class> named = values::Process_slots<Mode_class>::slot_for(id);
            return values::require(named->gate.run([&named] { return named->live.expired(); }), values::Rhino_error::declined).and_then([&] {
                return state.modes.add([&](rasm_rhino_handle) {
                    auto held = std::make_shared<Realtime_mode>(values::Registration{callbacks}, hud, mode.fast_draw, mode.capture_progress);
                    std::call_once(named->registered, [&] { RhRdk::Realtime::DisplayMode::Factory::Register(std::make_unique<Mode_factory>(id, named)); });
                    named->gate.run([&] {
                        named->live = held;
                        named->name = name;
                    });
                    held->callbacks.adopt();
                    return held;
                });
            });
        },
        values::require_callbacks(callbacks).and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); }).and_then([&mode] { return values::wide_text(mode.name); }),
        values::flag_set_of(mode.hud));
}

auto set_mode_state(State& state, rasm_rhino_handle mode, std::uint32_t instance, const rasm_rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const std::shared_ptr<Realtime_mode>& held, ON_wString status) {
            const std::shared_ptr<Realtime_engine> engine = held->gate.run([&] -> std::shared_ptr<Realtime_engine> {
                const auto found = held->engines.find(instance);
                return found == held->engines.end() ? nullptr : found->second.lock();
            });
            return values::present(engine.get(), values::Rhino_error::missing).transform([&](Realtime_engine& shown) { shown.show(stated, std::move(status)); });
        },
        state.modes.find(mode),
        values::wide_text(stated.status));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_realtime_camera_read(const void* view, const void* _Nullable viewport, rasm_rhino_realtime_camera* camera) noexcept {
    return values::boundary(
        [viewport](const ON_3dmView& source, rasm_rhino_realtime_camera& read) {
            return values::present(static_cast<ON_Viewport*>(read.view), values::Rhino_error::invalid).transform([&](ON_Viewport& target) {
                target = source.m_vp;
                std::ranges::for_each(values::borrowed(static_cast<const ON_Viewport*>(viewport)), [&read](const ON_Viewport& given) {
                    std::ranges::for_each(values::borrowed(static_cast<ON_Viewport*>(read.viewport)), [&given](ON_Viewport& copied) { copied = given; });
                });
                read.blur = render::focal_blurs.encode(source.FocalBlurMode()).value_or(rasm_rhino_focal_blur_none);
                read.blur_distance = source.FocalBlurDistance();
                read.blur_aperture = source.FocalBlurAperture();
                read.blur_jitter = source.FocalBlurJitter();
                read.blur_samples = source.FocalBlurSampleCount();
            });
        },
        values::borrowed(static_cast<const ON_3dmView*>(view)),
        values::borrowed(camera));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_mesh_read(const void* mesh, void* copy) noexcept {
    return values::boundary([](const ON_Mesh& source, ON_Mesh& target) { return std::expected<void, values::Rhino_error>{}.transform([&] { target = source; }); },
        values::borrowed(static_cast<const ON_Mesh*>(mesh)),
        values::borrowed(static_cast<ON_Mesh*>(copy)));
}

extern "C" rasm_rhino_status rasm_rhino_realtime_material_read(const void* material, rasm_rhino_rows archive) noexcept {
    return values::boundary(
        [&archive](const auto&, const ON_Material& source) {
            return values::written(source,
                rasm_rhino_archive{.data = nullptr, .count = 0U, .version = ON_BinaryArchive::CurrentArchiveVersion(), .opennurbs = 0U},
                [&archive](const rasm_rhino_archive& written) { values::deliver(archive, std::views::single(written)); });
        },
        values::borrowed(archive.receive),
        values::borrowed(static_cast<const ON_Material*>(material)));
}

}
