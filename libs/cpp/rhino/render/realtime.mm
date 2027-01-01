#include "realtime.h"

#include <algorithm>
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

#include <IRhRdkRenderWindow.h>
#include <RhRdkPlugIn.h>
#include <RhRdk_RDP_DisplayPipeline.h>
#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/requirements.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/identities.h"
#include "rhino/registrations.hxx"
#include "rhino/slot_map.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"

#include "sessions.hxx"

using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::find;
using data::outcomes::present;
using data::outcomes::require;

namespace rhino::render {

// --- [TYPES] ---------------------------------------------------------------------------

class Realtime_engine;

struct Realtime_mode final : values::Live_registration {
    values::Registration<rhino_realtime_callbacks> callbacks;
    rhino_realtime_hud_flags hud;
    bool fast_draw;
    bool capture_progress;
    values::Unfair_lock gate{};
    std::flat_map<std::uint32_t, std::weak_ptr<Realtime_engine>> engines{};
    std::uint64_t next{};

    Realtime_mode(values::Registration<rhino_realtime_callbacks> held, rhino_realtime_hud_flags shown, bool fast, bool captured) noexcept
        : callbacks{std::move(held)}, hud{shown}, fast_draw{fast}, capture_progress{captured} {}
};

class Realtime_engine final : public RhRdk::Realtime::DisplayMode, public std::enable_shared_from_this<Realtime_engine> {
    struct Run {
        boost::scope::unique_resource<ON_UUID, Dispose_session> session{};
        std::uint32_t instance;
        bool captured;
        rhino_realtime_state state{};
        ON_wString status{};

        Run(std::uint32_t id, bool capture) noexcept
            : instance{id}, captured{capture} {}

        auto window() const -> std::optional<IRhRdkRenderWindow&> { return borrowed(RhRdkFindRenderWindow(session.get())); }
    };

public:
    Realtime_engine(const CRhinoDisplayPipeline& pipeline, const ON_UUID& id, ON_wString name, std::weak_ptr<Realtime_mode> mode)
        : DisplayMode{pipeline}, id_{id}, name_{std::move(name)}, mode_{std::move(mode)} {}

    Realtime_engine(Realtime_engine&&) = delete;
    auto operator=(Realtime_engine&&) -> Realtime_engine& = delete;

    ~Realtime_engine() override;

    // --- [RENDERER]

    auto ClassId() const -> const UUID& override { return id_; }

    auto StartRenderer(const ON_2iSize& size, const CRhinoDoc& document, const ON_3dmView& view, const ON_Viewport& viewport, const DisplayMode* parent) -> bool override {
        return values::contain(false, [&] {
            const values::Protected_region region;
            const auto mode = mode_.lock();
            const auto reserve = [&] {
                const std::scoped_lock lock{gate_, mode->gate};
                return require(!pending_ && mode->active(), values::Rhino_error::declined)
                    .and_then([&] { return values::bounded_count<std::uint32_t>(mode->next); })
                    .transform([&](std::uint32_t instance) {
                        const auto run = std::make_shared<Run>(instance, parent != nullptr);
                        mode->engines.emplace(instance, weak_from_this());
                        ++mode->next;
                        pending_ = run;
                        return run;
                    });
            };
            const auto start = [&](const std::shared_ptr<Run>& run) {
                const auto release_pending = [&] noexcept {
                    const auto reservation = borrowed(pending_ == run ? &pending_ : nullptr);
                    std::ranges::for_each(reservation, [](auto& held) static { held.reset(); });
                };
                auto abandon = boost::scope::make_scope_exit([&] noexcept {
                    const std::scoped_lock lock{gate_, mode->gate};
                    release_pending();
                    mode->engines.erase(run->instance);
                });
                const auto start_event = [&] {
                    const auto attributes = borrowed(CRhinoDisplayPipeline::FromRuntimeSerialNumber(PipelineRuntimeSerialNumber())).and_then([](const CRhinoDisplayPipeline& pipeline) static {
                        return borrowed(pipeline.DisplayAttrs());
                    });
                    const int passes = attributes.transform(&CDisplayPipelineAttributes::RealtimeRenderPasses).value_or(0);
                    return rhino_realtime_event{
                        .viewport = &viewport,
                        .mode = std::bit_cast<rhino_uuid>(attributes.transform(&CDisplayPipelineAttributes::Id).value_or(ON_nil_uuid)),
                        .viewport_id = std::bit_cast<rhino_uuid>(viewport.ViewportId()),
                        .document = document.RuntimeSerialNumber(),
                        .width = size.cx,
                        .height = size.cy,
                        .maximum_passes = parent == nullptr || passes > 0 ? passes : parent->LastRenderedPass(),
                        .kind = rhino_realtime_event_kind_start,
                        .for_capture = run->captured
                    };
                };
                const auto begin = [&](auto session) {
                    run->session = std::move(session);
                    return gate_.run([&] { return pending_ == run; }) && raise(*run, start_event());
                };
                const auto commit = [&] {
                    const auto prior = gate_.run([&] {
                        const bool accepted = pending_ == run && mode->active();
                        release_pending();
                        return accepted ? std::optional{std::exchange(running_, run)} : std::nullopt;
                    });
                    abandon.set_active(false);
                    stop(prior.value_or(run));
                    return prior.has_value();
                };
                return open_session(document, id_, view, size).transform(begin).value_or(false) && commit();
            };
            return mode && reserve().transform(start).value_or(false);
        });
    }

    auto OnRenderSizeChanged(const ON_2iSize& size) -> bool override {
        return values::contain(false, [&] {
            const auto run = running();
            return run && raise(*run, {.width = size.cx, .height = size.cy, .kind = rhino_realtime_event_kind_resize}) && run == running();
        });
    }

    auto ShutdownRenderer() -> void override {
        stop(gate_.run([this] {
            pending_.reset();
            return std::exchange(running_, nullptr);
        }));
    }

    auto RendererIsAvailable() const -> bool override {
        return holds([](const Realtime_mode&) static { return true; });
    }

    auto CreateWorld(const CRhinoDoc& document, const ON_3dmView&, const CDisplayPipelineAttributes& attributes) -> void override {
        notify({.mode = std::bit_cast<rhino_uuid>(attributes.Id()), .document = document.RuntimeSerialNumber(), .kind = rhino_realtime_event_kind_settings});
    }

    auto OnDisplayPipelineSettingsChanged(const CDisplayPipelineAttributes& attributes) -> void override {
        DisplayMode::OnDisplayPipelineSettingsChanged(attributes);
        notify({.mode = std::bit_cast<rhino_uuid>(attributes.Id()), .kind = rhino_realtime_event_kind_settings});
    }

    auto UseFastDraw() -> bool override { return holds(&Realtime_mode::fast_draw); }

    auto ShowCaptureProgress() const -> bool override { return holds(&Realtime_mode::capture_progress); }

    auto EVF(const wchar_t* function, void* data) -> void* override {
        const bool requested = function != nullptr && std::wstring_view{function} == L"RenderWindow";
        const auto window = values::contain(std::nullopt, [&] {
            const auto run = requested ? running() : nullptr;
            return run ? run->window() : std::nullopt;
        });
        return requested ? (window ? &*window : nullptr) : DisplayMode::EVF(function, data);
    }

    // --- [STATE]

    auto show(std::uint32_t instance, rhino_realtime_state stated, ON_wString status) -> std::expected<void, values::Rhino_error> {
        stated.status = {};
        return gate_
            .run([&] {
                const auto& run = pending_ && pending_->instance == instance ? pending_ : running_;
                return require(run && run->instance == instance, values::Rhino_error::missing).transform([&] {
                    run->state = stated;
                    std::swap(run->status, status);
                    return borrowed(run == running_ ? this : nullptr);
                });
            })
            .transform([](std::optional<Realtime_engine&> visible) static { std::ranges::for_each(visible, &Realtime_engine::SignalUpdate); });
    }

    auto LastRenderedPass() const -> int override { return stated(&rhino_realtime_state::pass); }

    auto Progress() const -> double override { return stated(&rhino_realtime_state::progress); }

    auto IsRendererStarted() const -> bool override { return stated(&rhino_realtime_state::started) != 0; }

    auto IsCompleted() const -> bool override { return stated(&rhino_realtime_state::completed); }

    auto IsFrameBufferAvailable(const ON_3dmView& view) const -> bool override {
        const auto requested = ComputeViewportCRC(view.m_vp);
        return gate_.run([&] { return running_ && running_->state.frame_available && (running_->state.locked || running_->captured || running_->state.frame == requested); });
    }

    auto HUDCallbacks() const -> const IHUDCallbacks* override { return &hud_; }

    // --- [FRAMES]

    auto DrawOrLockRendererFrameBuffer(const FRAME_BUFFER_INFO_INPUTS& input, FRAME_BUFFER_INFO_OUTPUTS& outputs) -> bool override {
        return values::contain(false, [&] {
            const auto run = running();
            const auto reserve = [&] { return gate_.run([&] { return require(!locked_ && running_ == run, values::Rhino_error::declined).transform([&] { locked_ = run; }); }); };
            const auto draw = [&] {
                auto release = boost::scope::make_scope_exit([this] noexcept { gate_.run([this] { locked_.reset(); }); });
                const bool drawn = run->window().transform([&](IRhRdkRenderWindow& window) { return DrawOrLockRendererFrameBufferImpl(*this, window, input, outputs); }).value_or(false);
                release.set_active(!drawn);
                return drawn;
            };
            return run && raise(*run, {.pipeline = input.pipeline, .kind = rhino_realtime_event_kind_frame_buffer}) && reserve() && draw();
        });
    }

    auto UnlockRendererFrameBuffer() -> void override {
        values::contain([this] {
            const auto run = gate_.run([this] { return std::exchange(locked_, nullptr); });
            std::ranges::for_each(borrowed(run.get()).and_then(&Run::window), [this](IRhRdkRenderWindow& held) { UnlockRendererFrameBufferImpl(*this, held); });
        });
    }

    auto PushDynamicMeshes() -> void override {
        DisplayMode::PushDynamicMeshes();
        notify({.kind = rhino_realtime_event_kind_dynamic_meshes});
    }

    auto UpdateDynamicMesh(const ON_Mesh& mesh, const ON_Material& material) -> void override {
        DisplayMode::UpdateDynamicMesh(mesh, material);
        notify({.mesh = &mesh, .material = &material, .kind = rhino_realtime_event_kind_dynamic_mesh});
    }

protected:
    auto OnPreDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPreDrawObjects(pipeline);
        notify({.pipeline = &pipeline, .kind = rhino_realtime_event_kind_before_objects});
    }

    auto OnPostDrawObjects(CRhinoDisplayPipeline& pipeline) -> void override {
        DisplayMode::OnPostDrawObjects(pipeline);
        notify({.pipeline = &pipeline, .kind = rhino_realtime_event_kind_after_objects});
    }

private:
    class Hud final : public IHUDCallbacks3 {
    public:
        explicit Hud(const Realtime_engine& engine [[clang::lifetimebound]]) noexcept
            : engine_{engine} {}

        Hud(Hud&&) = delete("the engine hands Rhino this HUD's address");
        auto operator=(Hud&&) -> Hud& = delete("the engine hands Rhino this HUD's address");

        ~Hud() override;

        auto ProductName() const -> ON_wString override { return engine_.name_; }

        auto CustomStatusText() const -> ON_wString override {
            return engine_.gate_.run([this] { return engine_.running_ ? engine_.running_->status : ON_wString{}; });
        }

        auto MaximumPasses() const -> int override { return engine_.stated(&rhino_realtime_state::maximum_passes); }

        auto LastRenderedPass() const -> int override { return engine_.LastRenderedPass(); }

        auto RendererPaused() const -> bool override { return engine_.stated(&rhino_realtime_state::paused); }

        auto RendererLocked() const -> bool override { return engine_.stated(&rhino_realtime_state::locked); }

        auto PostEffectsOn() const -> bool override { return engine_.stated(&rhino_realtime_state::post_effects); }

        auto RenderStartTime() const -> time_t override { return std::chrono::system_clock::to_time_t(std::chrono::sys_time<std::chrono::milliseconds>{started()}); }

        auto RenderStartTimeInMilliseconds() const -> ON__UINT64 override { return static_cast<ON__UINT64>(started().count()); }

        auto Show() const -> bool override { return shows(rhino_realtime_hud_flags_shown); }

        auto ShowControls() const -> bool override { return shows(rhino_realtime_hud_flags_controls); }

        auto ShowPasses() const -> bool override { return shows(rhino_realtime_hud_flags_passes); }

        auto ShowMaximumPasses() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes); }

        auto AllowMaximumPassesEdit() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes_edit); }

        auto ShowCustomStatusText() const -> bool override { return shows(rhino_realtime_hud_flags_status_text); }

        auto ShowPostEffectsOnControl() const -> bool override { return shows(rhino_realtime_hud_flags_post_effects); }

        auto SetMaximumPasses(int passes) const -> void override { engine_.notify({.maximum_passes = passes, .kind = rhino_realtime_event_kind_maximum_passes}); }

        auto SetPaused(bool paused) const -> void override { engine_.notify({.kind = rhino_realtime_event_kind_paused, .enabled = paused}); }

        auto SetLocked(bool locked) const -> void override { engine_.notify({.kind = rhino_realtime_event_kind_locked, .enabled = locked}); }

        auto SetPostEffectsOn(bool shown) const -> void override { engine_.notify({.kind = rhino_realtime_event_kind_post_effects, .enabled = shown}); }

        auto OnStatusBarMouseEvent(StatusBarComponent component, MouseClickType click, int) const -> void override {
            const auto part = magic_enum::enum_cast<rhino_realtime_status_bar_component>(std::to_underlying(component));
            const auto button = magic_enum::enum_cast<rhino_realtime_mouse_click>(std::to_underlying(click));
            std::ranges::for_each(std::views::zip(part, button), [this](const auto& pair) {
                const auto& [item, gesture] = pair;
                engine_.notify({.component = item, .click = gesture, .kind = rhino_realtime_event_kind_status_bar});
            });
        }

        auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    private:
        auto started() const -> std::chrono::milliseconds { return std::chrono::milliseconds{engine_.stated(&rhino_realtime_state::started)}; }

        auto shows(rhino_realtime_hud_flags flag) const -> bool {
            return engine_.holds([flag](const Realtime_mode& mode) { return magic_enum::enum_flags_test(mode.hud, flag); });
        }

        const Realtime_engine& engine_;
    };

    auto running() const -> std::shared_ptr<Run> {
        return gate_.run([this] { return running_; });
    }

    auto stop(const std::shared_ptr<Run>& run) const noexcept -> void {
        values::contain([&] {
            const auto mode = run ? mode_.lock() : nullptr;
            std::ranges::for_each(borrowed(mode.get()), [this, &run](Realtime_mode& registered) {
                registered.gate.run([&] { registered.engines.erase(run->instance); });
                return raise(*run, {.kind = rhino_realtime_event_kind_stop});
            });
        });
    }

    template <typename Value>
    auto stated(Value rhino_realtime_state::* member) const -> Value {
        return gate_.run([this, member] { return running_ ? running_->state.*member : Value{}; });
    }

    auto holds(std::predicate<const Realtime_mode&> auto test) const -> bool {
        const values::Protected_region region;
        const auto live = mode_.lock();
        return live && live->active() && std::invoke(test, *live);
    }

    auto raise(const Run& run, rhino_realtime_event event) const noexcept -> bool {
        event.session = std::bit_cast<rhino_uuid>(run.session.get());
        event.instance = run.instance;
        return values::contain(false, [&] { return holds([&event](const Realtime_mode& mode) { return mode.callbacks.ask(event) && mode.active(); }); });
    }

    auto notify(rhino_realtime_event event) const noexcept -> void {
        const auto run = running();
        std::ranges::for_each(borrowed(run.get()), [this, &event](const Run& active) { return raise(active, event); });
    }

    ON_UUID id_;
    ON_wString name_;
    std::weak_ptr<Realtime_mode> mode_;
    Hud hud_{*this};
    values::Unfair_lock gate_{};
    std::shared_ptr<Run> pending_;
    std::shared_ptr<Run> running_;
    std::shared_ptr<Run> locked_;
};

Realtime_engine::~Realtime_engine() {
    UnlockRendererFrameBuffer();
    ShutdownRenderer();
}

Realtime_engine::Hud::~Hud() = default;

namespace {

struct Mode_class {
    values::Unfair_lock gate{};
    std::weak_ptr<Realtime_mode> live{};
    ON_wString name{};
    std::once_flag registered{};
    bool installing{};
};

class Mode_factory final : public RhRdk::Realtime::DisplayMode::Factory {
public:
    Mode_factory(const ON_UUID& id, Mode_class& named) noexcept
        : id_{id}, class_{named} {}

    Mode_factory(Mode_factory&&) = delete("Rhino owns the registered display mode factory by address");
    auto operator=(Mode_factory&&) -> Mode_factory& = delete("Rhino owns the registered display mode factory by address");

    auto Name() const -> ON_wString override {
        return class_.gate.run([this] { return class_.name; });
    }

    auto ClassId() const -> const UUID& override { return id_; }

    auto MakeDisplayEngine(const CRhinoDisplayPipeline& pipeline) const -> std::shared_ptr<RhRdk::Realtime::DisplayMode> override {
        return values::contain(nullptr, [&] -> std::shared_ptr<RhRdk::Realtime::DisplayMode> {
            const values::Protected_region region;
            auto [live, name] = class_.gate.run([this] { return std::pair{class_.live.lock(), class_.name}; });
            return live && live->active() ? std::make_shared<Realtime_engine>(pipeline, id_, std::move(name), live) : nullptr;
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    ON_UUID id_;
    Mode_class& class_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Realtime_modes::add(const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(mode.id);
    return build_from(
        [&](ON_wString name, rhino_realtime_hud_flags hud) {
            auto& named = values::process_slot<Mode_class>(id);
            const auto available = [&named] {
                const auto prior = named.gate.run([&named] { return named.live.lock(); });
                return require(!named.installing && (!prior || !prior->active()), values::Rhino_error::declined);
            };
            return require_rdk(values::Rhino_error::declined).and_then(available).and_then([&] {
                return modes_.add([&] {
                    auto held = std::make_shared<Realtime_mode>(values::Registration{callbacks, closing_}, hud, mode.fast_draw, mode.capture_progress);
                    std::call_once(named.registered, [&] {
                        named.installing = true;
                        const auto done = boost::scope::make_scope_exit([&named] noexcept { named.installing = false; });
                        named.gate.run([&] { named.name = name; });
                        RhRdk::Realtime::DisplayMode::Factory::Register(std::make_unique<Mode_factory>(id, named));
                    });
                    return values::Live_registration::adopt(std::move(held)).transform([&](std::shared_ptr<Realtime_mode> adopted) noexcept {
                        named.gate.run([&] noexcept {
                            named.name = std::move(name);
                            named.live = adopted;
                        });
                        return adopted;
                    });
                });
            });
        },
        values::require_callbacks(callbacks).and_then([&id] { return require(!ON_UuidIsNil(id), values::Rhino_error::invalid); }).and_then([&mode] { return values::terminated_text(mode.name); }),
        values::flag_set_of(mode.hud));
}

auto Realtime_modes::show(const rhino_realtime_state& stated, rhino_handle mode, std::uint32_t instance) const -> std::expected<void, values::Rhino_error> {
    return build_from(
        [&](ON_wString status, const std::shared_ptr<Realtime_mode>& held) {
            const auto engine = held->gate.run([&] { return find(held->engines, instance).transform(&std::weak_ptr<Realtime_engine>::lock).value_or(nullptr); });
            return present(engine.get(), values::Rhino_error::missing).and_then([&](Realtime_engine& shown) { return shown.show(instance, stated, std::move(status)); });
        },
        values::terminated_text(stated.status),
        modes_.copy(mode));
}

auto Realtime_modes::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> { return modes_.take(handle).transform(values::Live_registration::retire); }

extern "C" rhino_status rhino_realtime_copy(const ON_Object* source, ON_Object* copy) noexcept {
    return values::boundary([](const ON_Object& given, ON_Object& target) static { return require(target.CopyFrom(&given), values::Rhino_error::mismatched); }, borrowed(source), borrowed(copy));
}

}
