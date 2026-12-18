#include "rhino/viewport/pipelines.h"

#include <boost/scope/scope_exit.hpp>
#include <boost/scope/scope_success.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <rhinoSdkChannelAttributes.h>

#include <algorithm>
#include <array>
#include <bit>
#include <concepts>
#include <cstddef>
#include <expected>
#include <flat_map>
#include <format>
#include <functional>
#include <iterator>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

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

struct Field {
    rhino_viewport_flags flag;
    auto (*apply)(CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) -> std::expected<void, values::Rhino_error>;
    auto (*restore)(CRhinoViewport& viewport, const Settings& held) -> std::expected<void, values::Rhino_error>;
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

class Mode_profile final : public CRhinoProfileContext {
public:
    Mode_profile(std::wstring_view section, const ON_UUID& id)
        : CRhinoProfileContext{cl_global_current_user}, root_{[&] {
              ON_wString uuid;
              return std::format(L"{}\\{}", section, ON_UuidToString(id, uuid));
          }()} {}

    using CRhinoProfileContext::LoadProfileString;
    using CRhinoProfileContext::SaveProfileString;

    auto GetNewIterator(const wchar_t*) -> CRhinoProfileContextIterator* override { return nullptr; }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const char* value) const -> bool override { return SaveProfileString(section, key, ON_wString{value}.Array()); }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const wchar_t* value) const -> bool override {
        const auto name = key_of(section == nullptr ? L"" : section, key == nullptr ? std::nullopt : std::optional<std::wstring_view>{key});
        return name
            .transform([&](Entry_view held) {
                insert(held.section, held.name, ON_wString{value});
                return true;
            })
            .value_or(false);
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        return key_of(section == nullptr ? L"" : section, key == nullptr ? std::nullopt : std::optional<std::wstring_view>{key})
            .and_then([this](Entry_view name) -> std::optional<const ON_wString&> {
                const auto found = rows_.find(name);
                return found == rows_.end() ? std::nullopt : std::optional<const ON_wString&>{found->second};
            })
            .transform([&value](const ON_wString& text) {
                value = text;
                return true;
            })
            .value_or(false);
    }

    auto read(const rhino_rows& receiver) const -> void {
        values::Text_rows texts;
        const auto rows = rows_ | std::views::transform([&texts](const auto& pair) {
            const auto& [key, value] = pair;
            return rhino_mode_row{.section = texts.view(key.section), .key = texts.view(key.name), .value = texts.view(value)};
        }) | std::ranges::to<std::vector>();
        values::deliver(receiver, rows);
    }

    auto write(std::span<const rhino_mode_row> rows) -> std::expected<void, values::Rhino_error> {
        return values::each(rows, [this](const rhino_mode_row& row) {
            return values::build_from([this](const ON_wString& section, const ON_wString& key, ON_wString value) { insert(values::view_of(section), values::view_of(key), std::move(value)); },
                values::terminated_text(row.section),
                values::terminated_text(row.key),
                values::terminated_text(row.value));
        });
    }

private:
    struct Entry_key {
        std::wstring section;
        std::wstring name;
    };

    struct Entry_view {
        std::wstring_view section;
        std::wstring_view name;
    };

    struct Entry_less {
        using is_transparent = void;

        template <typename Left, typename Right>
            requires values::One_of<Left, Entry_key, Entry_view> && values::One_of<Right, Entry_key, Entry_view>
        static auto operator()(const Left& left, const Right& right) noexcept -> bool {
            return left.section < right.section || (left.section == right.section && left.name < right.name);
        }
    };

    auto insert(std::wstring_view section, std::wstring_view key, ON_wString value) const -> void {
        rows_.insert_or_assign(Entry_key{.section = std::wstring{section}, .name = std::wstring{key}}, std::move(value));
    }

    auto key_of(std::wstring_view path, std::optional<std::wstring_view> key) const -> std::optional<Entry_view> {
        return key.and_then([&](std::wstring_view entry) {
            return (path.starts_with(root_) ? std::optional{path.substr(root_.size())} : std::nullopt).and_then([entry](std::wstring_view suffix) -> std::optional<Entry_view> {
                return suffix.empty() || suffix.front() == L'\\' ? std::optional{Entry_view{.section = suffix.substr(suffix.empty() ? 0U : 1U), .name = entry}} : std::nullopt;
            });
        });
    }

    std::wstring root_;
    mutable std::flat_map<Entry_key, ON_wString, Entry_less> rows_;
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

// --- [SETTINGS]

auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

auto engine_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayEngine>, values::Rhino_error> {
    return pipeline_of(viewport).and_then([](const CRhinoDisplayPipeline& pipeline) static { return values::present(pipeline.Engine(), values::Rhino_error::declined); });
}

template <auto Write, typename Target, typename Value>
    requires std::same_as<std::invoke_result_t<decltype(Write), Target&, Value>, bool>
auto write_setting(Target& target, Value value) -> std::expected<void, values::Rhino_error> {
    return values::require(std::invoke(Write, target, value), values::Rhino_error::declined);
}

template <auto Write, typename Target, typename Value>
    requires std::same_as<std::invoke_result_t<decltype(Write), Target&, Value>, void>
auto write_setting(Target& target, Value value) -> std::expected<void, values::Rhino_error> {
    std::invoke(Write, target, value);
    return {};
}

template <auto Host, auto Read, auto Write, auto Requested, auto Saved, auto Decode = [](auto value) static { return std::expected<decltype(value), values::Rhino_error>{value}; }>
constexpr auto setting(rhino_viewport_flags flag) -> Field {
    return Field{
        .flag = flag,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return Decode(settings.*Requested).and_then([&](auto value) {
                    return Host(viewport).and_then([&](auto target) {
                        held.*Saved = std::invoke(Read, target.get());
                        auto revert = boost::scope::make_scope_exit([&] noexcept { values::contain([&] { return write_setting<Write>(target.get(), held.*Saved); }); });
                        return write_setting<Write>(target.get(), value).transform([&] { revert.set_active(false); });
                    });
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { return Host(viewport).and_then([&](auto target) { return write_setting<Write>(target.get(), held.*Saved); }); }
    };
}

constexpr std::array fields{
    Field{
        .flag = rhino_viewport_flags_objects,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings&) static {
                return values::build_from([](CRhinoDisplayPipeline& pipeline, const ObjectArray& listed) static { pipeline.SetCustomDrawList(listed); },
                    pipeline_of(viewport),
                    values::elements_of(settings.objects, settings.object_count)
                        .and_then([](std::span<const rhino_object> stated) static { return values::traverse(stated, values::object_of); })
                        .and_then([](const std::vector<std::reference_wrapper<const CRhinoObject>>& found) static {
                            return values::simple_array_of(found, [](const CRhinoObject& object) static { return &object; });
                        }));
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings&) static { return pipeline_of(viewport).transform([](CRhinoDisplayPipeline& pipeline) static { pipeline.SetCustomDrawList(ObjectArray{}); }); }
    },
    Field{
        .flag = rhino_viewport_flags_level_of_detail,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return pipeline_of(viewport).and_then([&](CRhinoDisplayPipeline& pipeline) {
                    held.level_of_detail = pipeline.m_nLOD;
                    return values::require(pipeline.SetLevelOfDetail(settings.level_of_detail), values::Rhino_error::declined);
                });
            },
        .restore =
            [](CRhinoViewport& viewport, const Settings& held) static {
                return pipeline_of(viewport).and_then([&held](CRhinoDisplayPipeline& pipeline) {
                    return values::require(held.level_of_detail == 0U ? pipeline.ResetLevelOfDetail() : pipeline.SetLevelOfDetail(held.level_of_detail), values::Rhino_error::declined);
                });
            }
    },
    setting<engine_of, &CRhinoDisplayEngine::GetMultiSampleMode, &CRhinoDisplayEngine::SetMultiSampleMode, &rhino_viewport_settings::samples, &Settings::samples>(rhino_viewport_flags_samples),
    Field{
        .flag = rhino_viewport_flags_model_pose,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.model_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetModelXform(held.model_pose);
                    viewport.SetModelXform(pose);
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetModelXform(held.model_pose); }); }
    },
    Field{
        .flag = rhino_viewport_flags_marked_pose,
        .apply =
            [](CRhinoViewport& viewport, const rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.marked_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetMarkedObjectXform(&held.mark, held.marked_pose);
                    viewport.SetMarkedObjectXform(settings.mark, pose);
                });
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetMarkedObjectXform(held.mark, held.marked_pose); }); }
    },
    setting<pipeline_of, &CRhinoDisplayPipeline::m_dDesiredFrameRate, &CRhinoDisplayPipeline::SetDesiredFrameRate, &rhino_viewport_settings::frame_rate, &Settings::frame_rate, values::positive>(
        rhino_viewport_flags_frame_rate),
    setting<pipeline_of, &CRhinoDisplayPipeline::DynamicDisplayDowngradeEnabled, &CRhinoDisplayPipeline::EnableDynamicDisplayDowngrade, &rhino_viewport_settings::downgrade, &Settings::downgrade>(
        rhino_viewport_flags_downgrade)
};

// --- [MODES]

auto mode_of(rhino_uuid mode) -> std::expected<std::reference_wrapper<DisplayAttrsMgrListDesc>, values::Rhino_error> {
    return values::require_main_thread().and_then([mode] { return values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(mode)), values::Rhino_error::missing); });
}

auto mode_rows(const DisplayAttrsMgrListDesc& description, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return values::present(description.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attributes) {
        const auto* const section = CRhinoDisplayAttrsMgr::ProfileSection();
        Mode_profile profile{section, attributes.Id()};
        return values::require(description.SaveProfile(section, profile), values::Rhino_error::declined).transform([&] { profile.read(receiver); });
    });
}

auto write_mode_rows(DisplayAttrsMgrListDesc& live, rhino_uuid mode, std::span<const rhino_mode_row> rows, bool detached,
    std::optional<const DisplayAttrsMgrListDesc&> defaults = std::nullopt)
    -> std::expected<void, values::Rhino_error> {
    DisplayAttrsMgrListDesc held{live};
    return values::present(held.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attrs) {
        const auto* const section = CRhinoDisplayAttrsMgr::ProfileSection();
        Mode_profile profile{section, attrs.Id()};
        return values::require(!detached || live.SaveProfile(section, profile), values::Rhino_error::declined)
            .and_then([&] { return profile.write(rows); })
            .and_then([&] {
                held.LoadProfile(section, profile, defaults ? *defaults : live);
                held.m_bProfilePersistent = live.m_bProfilePersistent;
                return values::require(held.m_pAttrs != nullptr && ON_UuidCompare(held.m_pAttrs->Id(), std::bit_cast<ON_UUID>(mode)) == 0, values::Rhino_error::mismatched).and_then([&] {
                    return detached ? std::expected<void, values::Rhino_error>{}.transform([&] { live = held; })
                                    : values::require(held == live || CRhinoDisplayAttrsMgr::UpdateAttributes(held), values::Rhino_error::declined);
                });
            });
    });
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
        const auto viewport = live.load(std::memory_order_acquire) ? values::borrowed(pipeline.GetRhinoVP()) : std::nullopt;
        const auto channel = values::borrowed(m_pChannelAttrs);
        std::ranges::for_each(viewport, [&](const CRhinoViewport& shown) {
            std::ranges::for_each(channel, [&](CChannelAttributes& attributes) {
                rhino_frame_fill fill{};
                const rhino_frame_start frame{
                    .viewport = std::bit_cast<rhino_uuid>(shown.ViewportId()),
                    .fill = &fill,
                    .document = values::borrowed(shown.ParentView()).transform([](const CRhinoView& view) static { return CRhinoDoc::RuntimeSerialNumber(view.GetDocument()); }).value_or(0U),
                    .page_space = shown.View().m_view_type == ON::page_view_type,
                    .reserved = {}
                };
                const auto update = [&] {
                    attributes.m_eFrameBufferFillMode = FBFM_GRADIENT_4_COLOR;
                    attributes.m_GradTopLeft = values::color_of(fill.top_left);
                    attributes.m_GradBotLeft = values::color_of(fill.bottom_left);
                    attributes.m_GradTopRight = values::color_of(fill.top_right);
                    attributes.m_GradBotRight = values::color_of(fill.bottom_right);
                };
                constexpr auto unchanged = [] static noexcept {};
                registration.ask(frame) && fill.set ? update() : unchanged();
            });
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

// --- [SETTINGS]

Settings::~Settings() {
    values::contain([this] { return restore(); });
}

auto Settings::restore() noexcept -> std::expected<void, values::Rhino_error> {
    return values::pooled_catch(values::outcome_of, [this] -> std::expected<void, values::Rhino_error> {
        const auto flags = std::exchange(applied, rhino_viewport_flags_none);
        const auto revert = [this, flags](CRhinoViewport& target) {
            return std::ranges::fold_left(fields | std::views::reverse | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }),
                std::expected<void, values::Rhino_error>{},
                [this, &target](std::expected<void, values::Rhino_error> result, const Field& field) {
                    const auto restored = values::pooled_catch(values::outcome_of, [&] { return field.restore(target, *this); });
                    return result.and_then([&] { return restored; });
                });
        };
        return flags == rhino_viewport_flags_none ? std::expected<void, values::Rhino_error>{}
                                                  : values::borrowed(CRhinoViewport::FromViewportId(viewport)).transform(revert).value_or(std::expected<void, values::Rhino_error>{});
    });
}

auto apply_settings(Displays& displays, const rhino_viewport_settings& settings) -> std::expected<rhino_handle, values::Rhino_error> {
    using magic_enum::bitwise_operators::operator|;
    return values::build_from(
        [&](rhino_viewport_flags flags, CRhinoViewport& viewport) {
            auto held = std::make_unique<Settings>(viewport.ViewportId());
            return values::each(fields | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }), [&](const Field& field) {
                return field.apply(viewport, settings, *held).transform([&] { held->applied = held->applied | field.flag; });
            }).and_then([&] { return displays.settings.add([&held](rhino_handle) { return std::move(held); }); });
        },
        values::flag_set_of(settings.flags),
        values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(settings.viewport)), values::Rhino_error::missing));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rhino_status rhino_display_mode_rows_read(rhino_uuid mode, bool factory, rhino_rows rows) noexcept {
    return values::boundary(
        [mode, factory](const rhino_rows& receiver) {
            return mode_of(mode).and_then([&](const DisplayAttrsMgrListDesc& live) {
                if (!factory) {
                    return mode_rows(live, receiver);
                }
                DisplayAttrsMgrListDesc held{live};
                return values::require(held.GetBuiltInDefaults(held), values::Rhino_error::missing).and_then([&] { return mode_rows(held, receiver); });
            });
        },
        values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_rows_write(rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return mode_of(mode).and_then([&](DisplayAttrsMgrListDesc& live) {
            return values::elements_of(rows, count).and_then([&](std::span<const rhino_mode_row> entries) { return write_mode_rows(live, mode, entries, false); });
        });
    });
}

extern "C" rhino_status rhino_display_mode_rows_rebase(rhino_uuid mode, rhino_uuid basis, bool factory, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return mode_of(mode).and_then([&](DisplayAttrsMgrListDesc& live) {
            return mode_of(basis).and_then([&](const DisplayAttrsMgrListDesc& source) {
                DisplayAttrsMgrListDesc defaults{source};
                const auto& fallback = factory && defaults.GetBuiltInDefaults(defaults) ? defaults : source;
                return values::elements_of(rows, count).and_then([&](std::span<const rhino_mode_row> entries) {
                    return write_mode_rows(live, mode, entries, false, std::optional<const DisplayAttrsMgrListDesc&>{fallback});
                });
            });
        });
    });
}

extern "C" rhino_status rhino_display_mode_draft_rows_read(const void* draft, rhino_rows rows) noexcept {
    return values::boundary(
        [](const DisplayAttrsMgrListDesc& held, const rhino_rows& receiver) {
            return values::require_main_thread().and_then([&] { return mode_rows(held, receiver); });
        },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)), values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_draft_defaults(void* draft) noexcept {
    return values::boundary(
        [](DisplayAttrsMgrListDesc& description) static {
            return values::require_main_thread().and_then([&] {
                DisplayAttrsMgrListDesc defaults{description};
                return values::require(defaults.GetBuiltInDefaults(defaults), values::Rhino_error::missing)
                    .and_then([&] { return values::present(defaults.m_pAttrs, values::Rhino_error::missing); })
                    .and_then([&](CDisplayPipelineAttributes& attributes) {
                        return values::present(description.m_pAttrs, values::Rhino_error::missing).transform([&](const CDisplayPipelineAttributes& prior) {
                            attributes.SetUuid(prior.Id());
                            defaults.m_bProfilePersistent = description.m_bProfilePersistent;
                            description = defaults;
                        });
                    });
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_draft_lights(void* draft, const rhino_mode_light* lights, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& description) {
            return values::require_main_thread()
                .and_then([=] { return values::require(count >= 1U && count <= 8U, values::Rhino_error::out_of_range); })
                .and_then([=] { return values::elements_of(lights, count); })
                .and_then([](std::span<const rhino_mode_light> entries) static {
                    return values::traverse(entries, [](const rhino_mode_light& entry) static {
                        auto direction = std::bit_cast<ON_3dVector>(entry.direction);
                        return values::require(direction.IsValid() && direction.Unitize(), values::Rhino_error::invalid).transform([&] {
                            ON_Light light;
                            light.SetStyle(ON::camera_directional_light);
                            light.SetDirection(direction);
                            light.SetDiffuse(values::color_of(entry.diffuse));
                            light.SetSpecular(values::color_of(entry.specular));
                            return light;
                        });
                    });
                })
                .and_then([&](const auto& custom) {
                    return values::present(description.m_pAttrs, values::Rhino_error::missing).transform([&](CDisplayPipelineAttributes& attributes) {
                        attributes.m_Lights.Empty();
                        std::ranges::for_each(custom, [&](const ON_Light& light) { attributes.m_Lights.Append(light); });
                        attributes.m_bUseLightColor = true;
                        attributes.m_eLightingScheme = LS_CUSTOM_LIGHTING;
                    });
                });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_draft_rows_write(void* draft, rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& held) {
            return values::require_main_thread().and_then([&] { return values::elements_of(rows, count); })
                .and_then([&](std::span<const rhino_mode_row> entries) { return write_mode_rows(held, mode, entries, true); });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent) noexcept {
    return values::boundary([=] {
        const auto uuid = std::bit_cast<ON_UUID>(id);
        return mode_of(source)
            .and_then([&](const DisplayAttrsMgrListDesc& basis) {
                return values::require(!ON_UuidIsNil(uuid), values::Rhino_error::invalid)
                    .and_then([&] { return values::require(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(uuid) == nullptr, values::Rhino_error::declined); })
                    .and_then([&] { return values::present(CRhinoDisplayAttrsMgr::CreateDuplicateAttrs(basis), values::Rhino_error::declined); });
            })
            .and_then([&](DisplayAttrsMgrListDesc& copy) {
                return values::present(copy.m_pAttrs, values::Rhino_error::missing).transform([&](CDisplayPipelineAttributes& attributes) {
                    attributes.SetUuid(uuid);
                    copy.m_bProfilePersistent = persistent;
                    copy.m_bAddToMenu = false;
                });
            });
    });
}

extern "C" rhino_status rhino_display_mode_concept_read(rhino_uuid* mode) noexcept {
    return values::boundary(values::borrowed(mode), [] static -> std::expected<rhino_uuid, values::Rhino_error> { return std::bit_cast<rhino_uuid>(CRhinoDisplayAttrsMgr::ArchitectureModeId()); });
}

extern "C" rhino_status rhino_display_mode_pipeline_read(rhino_uuid mode, rhino_uuid* pipeline) noexcept {
    return values::boundary(values::borrowed(pipeline), [mode] {
        return mode_of(mode).and_then([](const DisplayAttrsMgrListDesc& found) static {
            return values::present(found.m_pAttrs, values::Rhino_error::missing).transform([](const CDisplayPipelineAttributes& attributes) static {
                return std::bit_cast<rhino_uuid>(attributes.PipelineId());
            });
        });
    });
}

extern "C" rhino_status rhino_display_mode_pipelines_read(rhino_rows rows) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver) static {
            return values::require_main_thread().transform([&] {
                DisplayAttrsMgrList modes;
                CRhinoDisplayAttrsMgr::GetDisplayAttrsList(modes);
                const auto pipelines = std::views::indices(modes.Count()) |
                                       std::views::transform([&modes](int index) {
                                           return values::borrowed(modes[index].m_pAttrs).transform([](const CDisplayPipelineAttributes& attributes) static {
                                               return std::bit_cast<rhino_uuid>(attributes.PipelineId());
                                           });
                                       }) | std::views::join |
                                       std::ranges::to<std::vector>();
                values::deliver(receiver, pipelines);
            });
        },
        values::receiver_of(rows));
}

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

extern "C" rhino_status rhino_viewport_frame_rate_read(rhino_uuid viewport, uint32_t* frames_per_second) noexcept {
    return values::boundary(values::borrowed(frames_per_second), [viewport] {
        return values::require_main_thread()
            .and_then([viewport] { return values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(viewport)), values::Rhino_error::missing); })
            .and_then(pipeline_of)
            .transform(&CRhinoDisplayPipeline::GetFramesPerSecond);
    });
}

}
