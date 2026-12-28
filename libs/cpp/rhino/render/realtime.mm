#include "realtime.h"

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/unique_resource.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <bit>
#include <chrono>
#include <concepts>
#include <cstdint>
#include <ctime>
#include <expected>
#include <functional>
#include <memory>
#include <mutex>
#include <optional>
#include <ranges>
#include <string_view>
#include <tuple>
#include <utility>

#include "realtime.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/callbacks.hpp"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/registrations.hpp"
#include "rhino/values/text.hpp"
#include "windows.h"
#include "windows.hpp"

namespace rhino::render {

// --- [TYPES] ---------------------------------------------------------------------------

class Realtime_engine final : public RhRdk::Realtime::DisplayMode, public std::enable_shared_from_this<Realtime_engine> {
    struct Run {
        boost::scope::unique_resource<ON_UUID, Dispose_session> session{};
        std::uint32_t instance;
        std::chrono::system_clock::time_point started;
        bool captured;
        rhino_realtime_state state{};
        ON_wString status{};

        Run(std::uint32_t id, std::chrono::system_clock::time_point time, bool capture) noexcept
            : instance{id}, started{time}, captured{capture} {}

        auto window() const -> std::optional<IRhRdkRenderWindow&> { return values::borrowed(RhRdkFindRenderWindow(session.get())); }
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
        const auto started = std::chrono::system_clock::now();
        return values::contain(false, [&] {
            const values::Protected_region region;
            const auto mode = mode_.lock();
            const auto reserve = [&] {
                return gate_.run([&] {
                    return mode->gate.run([&] {
                        return values::require(!pending_ && mode->active(), values::Rhino_error::declined)
                            .and_then([&] { return values::bounded_count<std::uint32_t>(mode->next); })
                            .transform([&](std::uint32_t instance) {
                                const auto run = std::make_shared<Run>(instance, started, parent != nullptr);
                                mode->engines.emplace(instance, weak_from_this());
                                ++mode->next;
                                pending_ = run;
                                return run;
                            });
                    });
                });
            };
            const auto start = [&](const std::shared_ptr<Run>& run) {
                auto abandon = boost::scope::make_scope_exit([&] noexcept {
                    gate_.run([&] { std::ranges::for_each(pending_for(run), [](std::shared_ptr<Run>& held) static { held.reset(); }); });
                    mode->gate.run([&] { mode->engines.erase(run->instance); });
                });
                ON_Viewport port;
                rhino_render_view shown{};
                shown.viewport = &port;
                const auto accepted =
                    open_session(document, id_, view, size)
                        .and_then([&](auto session) {
                            run->session = std::move(session);
                            return read_camera(view, values::borrowed(&port), shown);
                        })
                        .transform([&] {
                            return gate_.run([&] { return pending_ == run; }) && raise(*run, rhino_realtime_event_kind_start, [&](rhino_realtime_event& event) {
                                const auto attributes =
                                    values::borrowed(CRhinoDisplayPipeline::FromRuntimeSerialNumber(PipelineRuntimeSerialNumber())).and_then([](const CRhinoDisplayPipeline& pipeline) static {
                                        return values::borrowed(pipeline.DisplayAttrs());
                                    });
                                event.view = &shown;
                                event.viewport = static_cast<const ON_Object*>(&viewport);
                                event.viewport_id = std::bit_cast<rhino_uuid>(viewport.ViewportId());
                                event.mode = std::bit_cast<rhino_uuid>(attributes.transform(&CDisplayPipelineAttributes::Id).value_or(ON_nil_uuid));
                                event.document = document.RuntimeSerialNumber();
                                event.width = size.cx;
                                event.height = size.cy;
                                event.for_capture = parent != nullptr;
                                const int passes = attributes.transform(&CDisplayPipelineAttributes::RealtimeRenderPasses).value_or(0);
                                event.maximum_passes = parent == nullptr || passes > 0 ? passes : parent->LastRenderedPass();
                            });
                        })
                        .value_or(false);
                const auto commit = [&] {
                    const auto prior = gate_.run([&] { return pending_ == run && mode->active() ? std::optional{std::exchange(running_, std::move(pending_))} : std::nullopt; });
                    abandon.set_active(!prior);
                    stop(prior.value_or(run));
                    return prior.has_value();
                };
                return accepted && commit();
            };
            return mode && reserve().transform(start).value_or(false);
        });
    }

    auto OnRenderSizeChanged(const ON_2iSize& size) -> bool override {
        return values::contain(false, [&] {
            const auto run = running();
            return run && raise(*run, rhino_realtime_event_kind_resize, [&size](rhino_realtime_event& event) {
                event.width = size.cx;
                event.height = size.cy;
            }) && run == running();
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
        notify(rhino_realtime_event_kind_settings, [&](rhino_realtime_event& event) {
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
        const auto run = requested ? running() : nullptr;
        const auto shown = run ? values::contain(std::nullopt, [&] { return run->window(); }) : std::nullopt;
        return shown ? &*shown : requested ? nullptr : DisplayMode::EVF(function, data);
    }

    // --- [STATE]

    auto show(std::uint32_t instance, rhino_realtime_state stated, ON_wString status) -> std::expected<void, values::Rhino_error> {
        stated.status = {};
        return gate_
            .run([&] {
                const auto& run = pending_ && pending_->instance == instance ? pending_ : running_;
                return values::require(run && run->instance == instance, values::Rhino_error::missing).transform([&] {
                    run->state = stated;
                    run->status = std::move(status);
                    return values::borrowed(run == running_ ? this : nullptr);
                });
            })
            .transform([](std::optional<Realtime_engine&> visible) static { std::ranges::for_each(visible, &Realtime_engine::SignalUpdate); });
    }

    auto LastRenderedPass() const -> int override { return stated(&rhino_realtime_state::pass); }

    auto Progress() const -> double override { return stated(&rhino_realtime_state::progress); }

    auto IsRendererStarted() const -> bool override { return stated(&rhino_realtime_state::started); }

    auto IsCompleted() const -> bool override { return stated(&rhino_realtime_state::completed); }

    auto IsFrameBufferAvailable(const ON_3dmView& view) const -> bool override {
        const auto shown = read(&Run::state);
        return shown.frame_available && (shown.locked || read(&Run::captured) || shown.frame == ComputeViewportCRC(view.m_vp));
    }

    auto HUDCallbacks() const -> const IHUDCallbacks* override { return &hud_; }

    // --- [FRAMES]

    auto DrawOrLockRendererFrameBuffer(const FRAME_BUFFER_INFO_INPUTS& input, FRAME_BUFFER_INFO_OUTPUTS& outputs) -> bool override {
        return values::contain(false, [&] {
            const auto run = running();
            const auto reserve = [&] { return gate_.run([&] { return values::require(!locked_ && running_ == run, values::Rhino_error::declined).transform([&] { locked_ = run; }); }); };
            const auto draw = [&] {
                auto release = boost::scope::make_scope_exit([this] noexcept { gate_.run([this] { locked_.reset(); }); });
                const bool drawn = run->window().transform([&](IRhRdkRenderWindow& window) { return DrawOrLockRendererFrameBufferImpl(*this, window, input, outputs); }).value_or(false);
                release.set_active(!drawn);
                return drawn;
            };
            return run && raise(*run, rhino_realtime_event_kind_frame_buffer, [&input](rhino_realtime_event& event) { event.pipeline = input.pipeline; }) && reserve() && draw();
        });
    }

    auto UnlockRendererFrameBuffer() -> void override {
        values::contain([this] {
            const auto run = gate_.run([this] { return std::exchange(locked_, nullptr); });
            std::ranges::for_each(values::borrowed(run.get()).and_then(&Run::window), [this](IRhRdkRenderWindow& held) { UnlockRendererFrameBufferImpl(*this, held); });
        });
    }

    auto PushDynamicMeshes() -> void override {
        DisplayMode::PushDynamicMeshes();
        notify(rhino_realtime_event_kind_dynamic_meshes, [](rhino_realtime_event&) static {});
    }

    auto UpdateDynamicMesh(const ON_Mesh& mesh, const ON_Material& material) -> void override {
        DisplayMode::UpdateDynamicMesh(mesh, material);
        notify(rhino_realtime_event_kind_dynamic_mesh, [&](rhino_realtime_event& event) {
            event.mesh = static_cast<const ON_Object*>(&mesh);
            event.material = static_cast<const ON_Object*>(&material);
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
        Hud(Hud&&) = delete("the engine hands Rhino this HUD's address");
        auto operator=(Hud&&) -> Hud& = delete("the engine hands Rhino this HUD's address");

        auto ProductName() const -> ON_wString override { return engine_.name_; }

        auto CustomStatusText() const -> ON_wString override { return engine_.read(&Run::status); }

        auto MaximumPasses() const -> int override { return engine_.stated(&rhino_realtime_state::maximum_passes); }

        auto LastRenderedPass() const -> int override { return engine_.LastRenderedPass(); }

        auto RendererPaused() const -> bool override { return engine_.stated(&rhino_realtime_state::paused); }

        auto RendererLocked() const -> bool override { return engine_.stated(&rhino_realtime_state::locked); }

        auto PostEffectsOn() const -> bool override { return engine_.stated(&rhino_realtime_state::post_effects); }

        auto RenderStartTime() const -> time_t override { return std::chrono::system_clock::to_time_t(engine_.read(&Run::started)); }

        auto RenderStartTimeInMilliseconds() const -> ON__UINT64 override {
            return static_cast<ON__UINT64>(std::chrono::duration_cast<std::chrono::milliseconds>(engine_.read(&Run::started).time_since_epoch()).count());
        }

        auto Show() const -> bool override { return shows(rhino_realtime_hud_flags_shown); }

        auto ShowControls() const -> bool override { return shows(rhino_realtime_hud_flags_controls); }

        auto ShowPasses() const -> bool override { return shows(rhino_realtime_hud_flags_passes); }

        auto ShowMaximumPasses() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes); }

        auto AllowMaximumPassesEdit() const -> bool override { return shows(rhino_realtime_hud_flags_maximum_passes_edit); }

        auto ShowCustomStatusText() const -> bool override { return shows(rhino_realtime_hud_flags_status_text); }

        auto ShowPostEffectsOnControl() const -> bool override { return shows(rhino_realtime_hud_flags_post_effects); }

        auto SetMaximumPasses(int passes) const -> void override {
            engine_.notify(rhino_realtime_event_kind_maximum_passes, [passes](rhino_realtime_event& event) { event.maximum_passes = passes; });
        }

        auto SetPaused(bool paused) const -> void override { request(rhino_realtime_event_kind_paused, paused); }

        auto SetLocked(bool locked) const -> void override { request(rhino_realtime_event_kind_locked, locked); }

        auto SetPostEffectsOn(bool shown) const -> void override { request(rhino_realtime_event_kind_post_effects, shown); }

        auto OnStatusBarMouseEvent(StatusBarComponent component, MouseClickType click, int) const -> void override {
            const auto part = magic_enum::enum_cast<rhino_realtime_status_bar_component>(std::to_underlying(component));
            const auto button = magic_enum::enum_cast<rhino_realtime_mouse_click>(std::to_underlying(click));
            std::ranges::for_each(std::views::zip(part, button),
                [this](auto pair) { engine_.notify(rhino_realtime_event_kind_status_bar, [&](rhino_realtime_event& event) { std::tie(event.component, event.click) = pair; }); });
        }

        auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

    private:
        auto shows(rhino_realtime_hud_flags flag) const -> bool {
            return engine_.holds([flag](const Realtime_mode& mode) { return magic_enum::enum_flags_test(mode.hud, flag); });
        }

        auto request(rhino_realtime_event_kind kind, bool enabled) const -> void {
            engine_.notify(kind, [enabled](rhino_realtime_event& event) { event.enabled = enabled; });
        }

        const Realtime_engine& engine_;
    };

    auto running() const -> std::shared_ptr<Run> {
        return gate_.run([this] { return running_; });
    }

    auto pending_for(const std::shared_ptr<Run>& run) noexcept [[clang::lifetimebound]] -> std::optional<std::shared_ptr<Run>&> {
        return pending_ == run ? std::optional<std::shared_ptr<Run>&>{pending_} : std::nullopt;
    }

    auto stop(const std::shared_ptr<Run>& run) const noexcept -> void {
        const auto mode = mode_.lock();
        values::contain([&] {
            return values::build_from(
                [&](const Run& ended, Realtime_mode& registered) {
                    registered.gate.run([&] { registered.engines.erase(ended.instance); });
                    return raise(ended, rhino_realtime_event_kind_stop, [](rhino_realtime_event&) static {});
                },
                values::present(run.get(), values::Rhino_error::missing),
                values::present(mode.get(), values::Rhino_error::missing));
        });
    }

    template <typename Value>
    auto read(Value Run::* member) const -> Value {
        return gate_.run([&] { return running_ ? (*running_).*member : Value{}; });
    }

    template <typename Value>
    auto stated(Value rhino_realtime_state::* member) const -> Value {
        return read(&Run::state).*member;
    }

    auto holds(std::predicate<const Realtime_mode&> auto test) const -> bool {
        const values::Protected_region region;
        const auto live = mode_.lock();
        return live && live->active() && std::invoke(test, *live);
    }

    auto raise(const Run& run, rhino_realtime_event_kind kind, std::invocable<rhino_realtime_event&> auto fill) const noexcept -> bool {
        return values::contain(false, [&] {
            return holds([&](const Realtime_mode& mode) {
                rhino_realtime_event event{};
                event.instance = run.instance;
                event.session = std::bit_cast<rhino_uuid>(run.session.get());
                event.kind = kind;
                std::invoke(fill, event);
                return mode.callbacks.ask(event) && mode.active();
            });
        });
    }

    auto notify(rhino_realtime_event_kind kind, std::invocable<rhino_realtime_event&> auto fill) const noexcept -> void {
        const auto run = running();
        std::ranges::for_each(values::borrowed(run.get()), [&](const Run& active) { return raise(active, kind, fill); });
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
};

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
            const values::Protected_region region;
            auto [live, name] = class_->gate.run([this] { return std::pair{class_->live.lock(), class_->name}; });
            return live && live->active() ? std::make_shared<Realtime_engine>(pipeline, id_, std::move(name), live) : nullptr;
        });
    }

    auto EVF(const wchar_t*, void*) -> void* override { return nullptr; }

private:
    ON_UUID id_;
    std::shared_ptr<Mode_class> class_;
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto Realtime_modes::add(const rhino_realtime_mode& mode, rhino_realtime_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(mode.id);
    return values::build_from(
        [&](const ON_wString& name, rhino_realtime_hud_flags hud) {
            const std::shared_ptr<Mode_class> named = values::Process_slots<Mode_class>::slot_for(id);
            return require_rdk(values::Rhino_error::declined)
                .and_then([&named] { return values::require(named->gate.run([&named] { return named->live.expired(); }), values::Rhino_error::declined); })
                .and_then([&] {
                    return modes_.add([&] {
                        auto held = std::make_shared<Realtime_mode>(values::Registration{callbacks, closing_}, hud, mode.fast_draw, mode.capture_progress);
                        named->gate.run([&] {
                            named->name = name;
                            named->live = held;
                        });
                        std::call_once(named->registered, [&] { RhRdk::Realtime::DisplayMode::Factory::Register(std::make_unique<Mode_factory>(id, named)); });
                        return values::Live_registration::adopt(std::move(held));
                    });
                });
        },
        values::require_callbacks(callbacks).and_then([&id] { return values::require(!ON_UuidIsNil(id), values::Rhino_error::invalid); }).and_then([&mode] {
            return values::terminated_text(mode.name);
        }),
        values::flag_set_of(mode.hud));
}

auto Realtime_modes::show(const rhino_realtime_state& stated, rhino_handle mode, std::uint32_t instance) const -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](ON_wString status, const std::shared_ptr<Realtime_mode>& held) {
            const auto engine = held->gate.run([&] {
                const auto found = held->engines.find(instance);
                return found == held->engines.end() ? nullptr : found->second.lock();
            });
            return values::present(engine.get(), values::Rhino_error::missing).and_then([&](Realtime_engine& shown) { return shown.show(instance, stated, std::move(status)); });
        },
        values::terminated_text(stated.status),
        modes_.copy(mode));
}

extern "C" rhino_status rhino_realtime_copy(const void* source, void* copy) noexcept {
    return values::boundary([](const ON_Object& given, ON_Object& target) static { return values::require(target.CopyFrom(&given), values::Rhino_error::mismatched); },
        values::borrowed(static_cast<const ON_Object*>(source)),
        values::borrowed(static_cast<ON_Object*>(copy)));
}

}
