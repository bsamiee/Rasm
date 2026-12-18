#include "rhino/viewport/realtime.h"

#include <boost/scope/scope_exit.hpp>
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
#include <optional>
#include <ranges>
#include <string_view>
#include <utility>

#include "rhino/render/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/viewport/displays.hpp"

namespace rhino::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto status_bar_components = values::Correspondence{
    values::Row{.encoded = rhino_realtime_status_bar_component_all, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::All},
    values::Row{.encoded = rhino_realtime_status_bar_component_play, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Play},
    values::Row{.encoded = rhino_realtime_status_bar_component_pause, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Pause},
    values::Row{.encoded = rhino_realtime_status_bar_component_stop, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Stop},
    values::Row{.encoded = rhino_realtime_status_bar_component_lock, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Lock},
    values::Row{.encoded = rhino_realtime_status_bar_component_unlock, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Unlock},
    values::Row{.encoded = rhino_realtime_status_bar_component_product_name, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::ProductName},
    values::Row{.encoded = rhino_realtime_status_bar_component_status_text, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::StatusText},
    values::Row{.encoded = rhino_realtime_status_bar_component_time, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::Time},
    values::Row{.encoded = rhino_realtime_status_bar_component_pass_amount, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::PassAmount},
    values::Row{.encoded = rhino_realtime_status_bar_component_post_effects_on, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::PostEffectsOn},
    values::Row{.encoded = rhino_realtime_status_bar_component_post_effects_off, .decoded = RhRdk::Realtime::DisplayMode::StatusBarComponent::PostEffectsOff}
};

constexpr auto mouse_clicks = values::Correspondence{
    values::Row{.encoded = rhino_realtime_mouse_click_left, .decoded = RhRdk::Realtime::DisplayMode::IHUDCallbacks3::MouseClickType::LeftClick},
    values::Row{.encoded = rhino_realtime_mouse_click_right, .decoded = RhRdk::Realtime::DisplayMode::IHUDCallbacks3::MouseClickType::RightClick},
    values::Row{.encoded = rhino_realtime_mouse_click_double, .decoded = RhRdk::Realtime::DisplayMode::IHUDCallbacks3::MouseClickType::DoubleClick}
};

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
    Realtime_engine(const CRhinoDisplayPipeline& pipeline, const ON_UUID& id, ON_wString name, std::weak_ptr<Realtime_mode> mode, std::uint32_t instance)
        : DisplayMode{pipeline}, id_{id}, name_{std::move(name)}, mode_{std::move(mode)}, instance_{instance} {}

    Realtime_engine(const Realtime_engine&) = delete;
    auto operator=(const Realtime_engine&) -> Realtime_engine& = delete;
    Realtime_engine(Realtime_engine&&) = delete;
    auto operator=(Realtime_engine&&) -> Realtime_engine& = delete;

    ~Realtime_engine() override;

    auto instance() const noexcept -> std::uint32_t { return instance_; }

    auto show(rhino_realtime_state stated, ON_wString status) -> std::expected<void, values::Rhino_error> {
        stated.status = {};
        return gate_
            .run([&] {
                return values::require(session_.has_value(), values::Rhino_error::missing).transform([&] {
                    state_ = stated;
                    status_ = std::move(status);
                });
            })
            .transform([this] { SignalUpdate(); });
    }

    // --- [RENDERER]

    auto ClassId() const -> const UUID& override { return id_; }

    auto StartRenderer(const ON_2iSize& size, const CRhinoDoc& document, const ON_3dmView& view, const ON_Viewport& viewport, const DisplayMode* parent) -> bool override {
        return values::contain(false, [&] {
            ShutdownRenderer();
            return values::borrowed(RhRdkNewRenderSession(document, id_))
                .transform([&](const IRhRdkRenderSession& opened) {
                    const ON_UUID session = opened.RenderSessionId();
                    auto close = boost::scope::make_scope_exit([this, session] noexcept { values::contain([&] { dispose(std::identity{}, session); }); });
                    gate_.run([&] {
                        session_ = session;
                        started_ = std::chrono::system_clock::now();
                    });
                    const auto attributes = values::borrowed(CRhinoDisplayPipeline::FromRuntimeSerialNumber(PipelineRuntimeSerialNumber())).and_then([](const CRhinoDisplayPipeline& pipeline) static {
                        return values::borrowed(pipeline.DisplayAttrs());
                    });
                    const bool sized = window()
                                           .transform([&](IRhRdkRenderWindow& shown) {
                                               shown.SetView(view);
                                               return shown.SetSize(size);
                                           })
                                           .value_or(false);
                    const bool accepted = sized && raise(rhino_realtime_event_kind_start, [&](rhino_realtime_event& event) {
                        event.session = std::bit_cast<rhino_uuid>(session);
                        event.view = &view;
                        event.viewport = &viewport;
                        event.mode = std::bit_cast<rhino_uuid>(attributes.transform(&CDisplayPipelineAttributes::Id).value_or(ON_nil_uuid));
                        event.document = document.RuntimeSerialNumber();
                        event.width = size.cx;
                        event.height = size.cy;
                        event.for_capture = parent != nullptr;
                        const int passes = attributes.transform(&CDisplayPipelineAttributes::RealtimeRenderPasses).value_or(0);
                        event.maximum_passes = parent == nullptr || passes > 0 ? passes : parent->LastRenderedPass();
                    });
                    close.set_active(!accepted);
                    return accepted;
                })
                .value_or(false);
        });
    }

    auto OnRenderSizeChanged(const ON_2iSize& size) -> bool override {
        return values::contain(false, [&] {
            return window()
                .transform([&](IRhRdkRenderWindow& shown) {
                    const ON_2iSize prior = shown.Size();
                    const ON_UUID session = shown.RenderSessionId();
                    auto restore = boost::scope::make_scope_exit(
                        [&] noexcept { values::contain([&] { std::ranges::for_each(values::borrowed(RhRdkFindRenderWindow(session)), [&](IRhRdkRenderWindow& found) { found.SetSize(prior); }); }); });
                    const bool accepted = shown.SetSize(size) && raise(rhino_realtime_event_kind_resize, [&size](rhino_realtime_event& event) {
                        event.width = size.cx;
                        event.height = size.cy;
                    });
                    restore.set_active(!accepted);
                    return accepted;
                })
                .value_or(false);
        });
    }

    auto ShutdownRenderer() -> void override {
        values::contain([this] {
            dispose([this](const ON_UUID& session) { notify(rhino_realtime_event_kind_stop, [&session](rhino_realtime_event& event) { event.session = std::bit_cast<rhino_uuid>(session); }); });
        });
    }

    auto RendererIsAvailable() const -> bool override { return !mode_.expired(); }

    auto CreateWorld(const CRhinoDoc& document, const ON_3dmView& view, const CDisplayPipelineAttributes& attributes) -> void override {
        notify(rhino_realtime_event_kind_settings, [&](rhino_realtime_event& event) {
            event.view = &view;
            event.mode = std::bit_cast<rhino_uuid>(attributes.Id());
            event.document = document.RuntimeSerialNumber();
        });
    }

    auto OnDisplayPipelineSettingsChanged(const CDisplayPipelineAttributes& attributes) -> void override {
        DisplayMode::OnDisplayPipelineSettingsChanged(attributes);
        notify(rhino_realtime_event_kind_settings, [&attributes](rhino_realtime_event& event) { event.mode = std::bit_cast<rhino_uuid>(attributes.Id()); });
    }

    auto UseFastDraw() -> bool override { return holds(&Realtime_mode::fast_draw); }

    auto ShowCaptureProgress() const -> bool override { return holds(&Realtime_mode::capture_progress); }

    auto EVF(const wchar_t* function, void* data) -> void* override {
        const bool requested = function != nullptr && std::wstring_view{function} == L"RenderWindow";
        const auto shown = requested ? values::contain(std::nullopt, [this] { return window(); }) : std::nullopt;
        return shown ? &*shown : requested ? nullptr : DisplayMode::EVF(function, data);
    }

    // --- [STATE]

    auto LastRenderedPass() const -> int override { return stated<&rhino_realtime_state::pass>(); }

    auto Progress() const -> double override { return stated<&rhino_realtime_state::progress>(); }

    auto IsRendererStarted() const -> bool override { return stated<&rhino_realtime_state::started>(); }

    auto IsCompleted() const -> bool override { return stated<&rhino_realtime_state::completed>(); }

    auto IsFrameBufferAvailable(const ON_3dmView&) const -> bool override { return stated<&rhino_realtime_state::frame_available>(); }

    auto HUDCallbacks() const -> const IHUDCallbacks* override { return &hud_; }

    // --- [FRAMES]

    auto DrawOrLockRendererFrameBuffer(const FRAME_BUFFER_INFO_INPUTS& input, FRAME_BUFFER_INFO_OUTPUTS& outputs) -> bool override {
        return values::contain(false, [&] {
            return gate_.run([this] { return session_; })
                .and_then([&](const ON_UUID& id) {
                    return raise(rhino_realtime_event_kind_frame_buffer, [&input](rhino_realtime_event& event) { event.pipeline = input.pipeline; }) ? values::borrowed(RhRdkFindRenderWindow(id))
                                                                                                                                                     : std::nullopt;
                })
                .transform([&](IRhRdkRenderWindow& shown) { return DrawOrLockRendererFrameBufferImpl(*this, shown, input, outputs); })
                .value_or(false);
        });
    }

    auto UnlockRendererFrameBuffer() -> void override {
        std::ranges::for_each(window(), [this](IRhRdkRenderWindow& held) { UnlockRendererFrameBufferImpl(*this, held); });
    }

    auto PushDynamicMeshes() -> void override {
        DisplayMode::PushDynamicMeshes();
        notify(rhino_realtime_event_kind_dynamic_meshes, [](rhino_realtime_event&) static {});
    }

    auto UpdateDynamicMesh(const ON_Mesh& mesh, const ON_Material& material) -> void override {
        DisplayMode::UpdateDynamicMesh(mesh, material);
        notify(rhino_realtime_event_kind_dynamic_mesh, [&](rhino_realtime_event& event) {
            event.mesh = &mesh;
            event.material = &material;
        });
    }

protected:
    auto OnPreDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPreDrawObjects(pipeline);
        notify(rhino_realtime_event_kind_before_objects, [&pipeline](rhino_realtime_event& event) { event.pipeline = &pipeline; });
    }

    auto OnPostDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPostDrawObjects(pipeline);
        notify(rhino_realtime_event_kind_after_objects, [&pipeline](rhino_realtime_event& event) { event.pipeline = &pipeline; });
    }

private:
    class Hud final : public IHUDCallbacks3 {
    public:
        explicit Hud(const Realtime_engine& engine [[clang::lifetimebound]]) noexcept
            : engine_{engine} {}

        ~Hud() override;
        Hud(const Hud&) = delete("the engine hands Rhino this HUD's address");
        auto operator=(const Hud&) -> Hud& = delete("the engine hands Rhino this HUD's address");
        Hud(Hud&&) = delete("the engine hands Rhino this HUD's address");
        auto operator=(Hud&&) -> Hud& = delete("the engine hands Rhino this HUD's address");

        auto ProductName() const -> ON_wString override { return engine_.get().name_; }

        auto CustomStatusText() const -> ON_wString override {
            const Realtime_engine& engine = engine_;
            return engine.gate_.run([&engine] { return engine.status_; });
        }

        auto MaximumPasses() const -> int override { return engine_.get().stated<&rhino_realtime_state::maximum_passes>(); }

        auto LastRenderedPass() const -> int override { return engine_.get().LastRenderedPass(); }

        auto RendererPaused() const -> bool override { return engine_.get().stated<&rhino_realtime_state::paused>(); }

        auto RendererLocked() const -> bool override { return engine_.get().stated<&rhino_realtime_state::locked>(); }

        auto PostEffectsOn() const -> bool override { return engine_.get().stated<&rhino_realtime_state::post_effects>(); }

        auto RenderStartTime() const -> time_t override { return std::chrono::system_clock::to_time_t(engine_.get().started()); }

        auto RenderStartTimeInMilliseconds() const -> ON__UINT64 override {
            return static_cast<ON__UINT64>(std::chrono::duration_cast<std::chrono::milliseconds>(engine_.get().started().time_since_epoch()).count());
        }

        auto Show() const -> bool override { return shows(rhino_realtime_hud_flags_shown); }

        auto ShowControls() const -> bool override { return shows(rhino_realtime_hud_flags_controls); }

        auto ShowPasses() const -> bool override { return shows(rhino_realtime_hud_flags_passes); }

        auto ShowMaximumPasses() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes); }

        auto AllowMaximumPassesEdit() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes_edit); }

        auto ShowCustomStatusText() const -> bool override { return shows(rhino_realtime_hud_flags_status_text); }

        auto ShowPostEffectsOnControl() const -> bool override { return shows(rhino_realtime_hud_flags_post_effects); }

        auto SetMaximumPasses(int passes) const -> void override {
            engine_.get().notify(rhino_realtime_event_kind_maximum_passes, [passes](rhino_realtime_event& event) { event.maximum_passes = passes; });
        }

        auto SetPaused(bool paused) const -> void override { request(rhino_realtime_event_kind_paused, paused); }

        auto SetLocked(bool locked) const -> void override { request(rhino_realtime_event_kind_locked, locked); }

        auto SetPostEffectsOn(bool shown) const -> void override { request(rhino_realtime_event_kind_post_effects, shown); }

        auto OnStatusBarMouseEvent(StatusBarComponent component, MouseClickType click, int) const -> void override {
            const auto pressed = status_bar_components.encode(component).and_then([&click](rhino_realtime_status_bar_component on) {
                return mouse_clicks.encode(click).transform([on](rhino_realtime_mouse_click by) {
                    return [on, by](rhino_realtime_event& event) {
                        event.component = on;
                        event.click = by;
                    };
                });
            });
            std::ranges::for_each(pressed, [this](const auto& fill) { engine_.get().notify(rhino_realtime_event_kind_status_bar, fill); });
        }

        auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    private:
        auto shows(rhino_realtime_hud_flags flag) const -> bool {
            return engine_.get().holds([flag](const Realtime_mode& mode) { return magic_enum::enum_flags_test(mode.hud, flag); });
        }

        auto request(rhino_realtime_event_kind kind, bool enabled) const -> void {
            engine_.get().notify(kind, [enabled](rhino_realtime_event& event) { event.enabled = enabled; });
        }

        std::reference_wrapper<const Realtime_engine> engine_;
    };

    auto window() const -> std::optional<IRhRdkRenderWindow&> {
        return gate_.run([this] { return session_; }).and_then([](const ON_UUID& id) static { return values::borrowed(RhRdkFindRenderWindow(id)); });
    }

    template <std::invocable<const ON_UUID&> Closing = std::identity>
    auto dispose(Closing closing = {}, std::optional<ON_UUID> failed = std::nullopt) -> void {
        const auto session = gate_.run([&] {
            const auto clear = [this] {
                state_ = {};
                status_.Empty();
                started_ = {};
                return std::exchange(session_, std::nullopt);
            };
            return session_.and_then([&](const ON_UUID& active) {
                const bool matches = failed.transform([&active](const ON_UUID& target) { return ON_UuidCompare(active, target) == 0; }).value_or(true);
                return matches ? clear() : std::nullopt;
            });
        });
        std::ranges::for_each(session, [&](const ON_UUID& id) {
            std::invoke(closing, id);
            std::ranges::for_each(values::borrowed(RhRdkFindRenderSession(id)), [](IRhRdkRenderSession& held) static { held.Dispose(); });
        });
    }

    template <auto Member>
    auto stated() const -> std::remove_cvref_t<std::invoke_result_t<decltype(Member), const rhino_realtime_state&>> {
        return gate_.run([this] { return state_.*Member; });
    }

    auto started() const -> std::chrono::system_clock::time_point {
        return gate_.run([this] { return started_; });
    }

    auto holds(std::predicate<const Realtime_mode&> auto test) const -> bool {
        const std::shared_ptr<const Realtime_mode> live = mode_.lock();
        return live != nullptr && std::invoke(test, *live);
    }

    auto event_of(rhino_realtime_event_kind kind, std::invocable<rhino_realtime_event&> auto fill) const -> rhino_realtime_event {
        rhino_realtime_event event{
            .pipeline = nullptr,
            .view = nullptr,
            .viewport = nullptr,
            .mesh = nullptr,
            .material = nullptr,
            .session = std::bit_cast<rhino_uuid>(ON_nil_uuid),
            .mode = std::bit_cast<rhino_uuid>(ON_nil_uuid),
            .document = 0U,
            .instance = instance_,
            .width = 0,
            .height = 0,
            .maximum_passes = 0,
            .component = rhino_realtime_status_bar_component_all,
            .click = rhino_realtime_mouse_click_left,
            .kind = kind,
            .enabled = false,
            .for_capture = false,
            .reserved = {}
        };
        std::invoke(fill, event);
        return event;
    }

    auto raise(rhino_realtime_event_kind kind, std::invocable<rhino_realtime_event&> auto fill) const noexcept -> bool {
        return values::contain(false, [&] {
            const std::shared_ptr<const Realtime_mode> live = mode_.lock();
            return live != nullptr && live->callbacks.ask(event_of(kind, fill)).has_value();
        });
    }

    auto notify(rhino_realtime_event_kind kind, std::invocable<rhino_realtime_event&> auto fill) const noexcept -> void {
        values::contain([&] {
            const std::shared_ptr<const Realtime_mode> live = mode_.lock();
            std::ranges::for_each(values::borrowed(live.get()), [&](const Realtime_mode& held) { held.callbacks.notify(event_of(kind, fill)); });
        });
    }

    ON_UUID id_;
    ON_wString name_;
    std::weak_ptr<Realtime_mode> mode_;
    std::uint32_t instance_;
    Hud hud_{*this};
    values::Unfair_lock gate_{};
    rhino_realtime_state state_{};
    ON_wString status_{};
    std::chrono::system_clock::time_point started_{};
    std::optional<ON_UUID> session_{};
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
            auto [live, name] = class_->gate.run([this] { return std::pair{class_->live.lock(), class_->name}; });
            return values::borrowed(live.get())
                .transform([&](Realtime_mode& mode) {
                    const auto engine = std::make_shared<Realtime_engine>(pipeline, id_, std::move(name), live, next_.fetch_add(1U, std::memory_order::relaxed));
                    mode.gate.run([&] {
                        std::erase_if(mode.engines, [](const auto& held) static { return held.second.expired(); });
                        mode.engines.insert_or_assign(engine->instance(), engine);
                    });
                    return engine;
                })
                .value_or(nullptr);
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

auto register_mode(Displays& displays, const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(mode.id);
    return values::build_from(
        [&](const ON_wString& name, rhino_realtime_hud_flags hud) {
            const std::shared_ptr<Mode_class> named = values::Process_slots<Mode_class>::slot_for(id);
            return render::require_rdk(values::Rhino_error::declined)
                .and_then([&named] { return values::require(named->gate.run([&named] { return named->live.expired(); }), values::Rhino_error::declined); })
                .and_then([&] {
                    return displays.modes.add([&](rhino_handle) {
                        auto held = std::make_shared<Realtime_mode>(values::Registration{callbacks}, hud, mode.fast_draw, mode.capture_progress);
                        named->gate.run([&] { named->name = name; });
                        std::call_once(named->registered, [&] { RhRdk::Realtime::DisplayMode::Factory::Register(std::make_unique<Mode_factory>(id, named)); });
                        held->callbacks.adopt();
                        named->gate.run([&] { named->live = held; });
                        return held;
                    });
                });
        },
        values::require_callbacks(callbacks).and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); }).and_then([&mode] {
            return values::terminated_text(mode.name);
        }),
        values::flag_set_of(mode.hud));
}

auto set_mode_state(Displays& displays, rhino_handle mode, std::uint32_t instance, const rhino_realtime_state& stated) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](ON_wString status, const std::shared_ptr<Realtime_mode>& held) {
            const std::shared_ptr<Realtime_engine> engine = held->gate.run([&] -> std::shared_ptr<Realtime_engine> {
                const auto found = held->engines.find(instance);
                return found == held->engines.end() ? nullptr : found->second.lock();
            });
            return values::present(engine.get(), values::Rhino_error::missing).and_then([&](Realtime_engine& shown) { return shown.show(stated, std::move(status)); });
        },
        values::terminated_text(stated.status),
        displays.modes.find(mode));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_realtime_camera_read(const void* view, const void* _Nullable viewport, rhino_realtime_camera* camera) noexcept {
    return values::boundary(
        [viewport](const ON_3dmView& source, rhino_realtime_camera& read) {
            return values::present(static_cast<ON_Viewport*>(read.view), values::Rhino_error::invalid).transform([&](ON_Viewport& target) {
                target = source.m_vp;
                std::ranges::for_each(values::borrowed(static_cast<const ON_Viewport*>(viewport)),
                    [&read](const ON_Viewport& given) { std::ranges::for_each(values::borrowed(static_cast<ON_Viewport*>(read.viewport)), [&given](ON_Viewport& copied) { copied = given; }); });
                read.blur = render::focal_blurs.encode(source.FocalBlurMode()).value_or(rhino_focal_blur_none);
                read.blur_distance = source.FocalBlurDistance();
                read.blur_aperture = source.FocalBlurAperture();
                read.blur_jitter = source.FocalBlurJitter();
                read.blur_samples = source.FocalBlurSampleCount();
            });
        },
        values::borrowed(static_cast<const ON_3dmView*>(view)),
        values::borrowed(camera));
}

extern "C" rhino_status rhino_realtime_mesh_read(const void* mesh, void* copy) noexcept {
    return values::boundary([](const ON_Mesh& source, ON_Mesh& target) { return std::expected<void, values::Rhino_error>{}.transform([&] { target = source; }); },
        values::borrowed(static_cast<const ON_Mesh*>(mesh)),
        values::borrowed(static_cast<ON_Mesh*>(copy)));
}

extern "C" rhino_status rhino_realtime_material_read(const void* material, rhino_rows archive) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver, const ON_Material& source) static {
            return values::written(source,
                rhino_archive{.data = nullptr, .count = 0U, .version = ON_BinaryArchive::CurrentArchiveVersion(), .opennurbs = 0U},
                [&receiver](const rhino_archive& written) { values::deliver(receiver, std::views::single(written)); });
        },
        values::receiver_of(archive),
        values::borrowed(static_cast<const ON_Material*>(material)));
}

}
