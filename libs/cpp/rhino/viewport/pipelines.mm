#include "rhino/viewport/pipelines.h"

#include <boost/scope/scope_fail.hpp>
#include <boost/scope/scope_success.hpp>
#include <magic_enum/magic_enum.hpp>
#include <magic_enum/magic_enum_bitwise.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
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
#include <tuple>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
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

constexpr auto* section_root = L"DisplayMode";

// --- [MODELS] --------------------------------------------------------------------------

struct Slot {
    values::Unfair_lock gate{};
    std::optional<const ON_ClassId&> identity{};
    std::weak_ptr<Pipeline> registered{};

    [[clang::no_destroy]] static constinit std::array<Slot, slot_count> table;
};

struct Field {
    rasm_rhino_viewport_flags flag;
    auto (*apply)(CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) -> std::expected<void, values::Rhino_error>;
    auto (*restore)(CRhinoViewport& viewport, const Settings& held) -> std::expected<void, values::Rhino_error>;
};

template <typename Text>
struct Profile_key {
    Text section;
    Text name;

    template <typename Other>
    auto operator<=>(const Profile_key<Other>& other) const noexcept -> std::weak_ordering {
        return std::tie(section, name) <=> std::tie(other.section, other.name);
    }
};

struct Profile_row {
    Profile_key<std::wstring> key;
    ON_wString value;
};

// --- [SERVICES] ------------------------------------------------------------------------

constinit std::array<Slot, slot_count> Slot::table{};

class Staged_pipeline final : public CRhinoDisplayPipeline_OGL {
public:
    explicit Staged_pipeline(Slot& slot [[clang::lifetimebound]]) noexcept
        : slot_{slot} {}

    auto ClassId() const -> const ON_ClassId* override { return slot_.get().identity ? &*slot_.get().identity : nullptr; }

    // --- [STAGES]

    auto InitFrameBuffer() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_frame_buffer, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::InitFrameBuffer(); });
    }

    auto CalcBoundingBox(ON_BoundingBox& box) -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_bounding_box, std::optional<ON_BoundingBox&>{box}, [&] { return CRhinoDisplayPipeline_OGL::CalcBoundingBox(box); });
    }

    auto CalcClippingPlanes(ClippingInfo& clipping) -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_clipping_planes, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::CalcClippingPlanes(clipping); });
    }

    auto SetupFrustum(const ClippingInfo& clipping) -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_frustum, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::SetupFrustum(clipping); });
    }

    auto SetupLighting() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_lighting, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::SetupLighting(); });
    }

    auto DrawBackground() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_background, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawBackground(); });
    }

    auto DrawMiddleground() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_middleground, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawMiddleground(); });
    }

    auto DrawForeground() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_foreground, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::DrawForeground(); });
    }

    auto DrawOverlays() -> void override {
        staged(rasm_rhino_pipeline_stage_flags_overlays, std::nullopt, [this] { CRhinoDisplayPipeline_OGL::DrawOverlays(); });
    }

    auto PostProcessFrameBuffer() -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_post_process, std::nullopt, [this] { return CRhinoDisplayPipeline_OGL::PostProcessFrameBuffer(); });
    }

    auto ShowFrameBuffer(HDC context) -> bool override {
        return staged(rasm_rhino_pipeline_stage_flags_show, std::nullopt, [&] { return CRhinoDisplayPipeline_OGL::ShowFrameBuffer(context); });
    }

private:
    template <std::invocable Base, typename Result = std::invoke_result_t<Base&>>
        requires values::One_of<Result, bool, void>
    auto staged(rasm_rhino_pipeline_stage_flags stage, std::optional<ON_BoundingBox&> box, Base base) noexcept -> Result {
        return values::contain([] static { return Result(); },
            [&] -> Result {
                const std::shared_ptr<Pipeline> held = slot_.get().gate.run([this] { return slot_.get().registered.lock(); });
                const auto raise = [&](const Pipeline& live) {
                    auto bounds = box.transform([](const ON_BoundingBox& stated) static { return std::bit_cast<rasm_rhino_bounding_box>(stated); });
                    const bool answered =
                        live.callbacks.ask(rasm_rhino_pipeline_stage{.pipeline = static_cast<CRhinoDisplayPipeline*>(this), .bounds = bounds ? &*bounds : nullptr, .stage = stage, .reserved = 0U})
                            .has_value();
                    std::ranges::for_each(box, [&bounds](ON_BoundingBox& stated) { stated = std::bit_cast<ON_BoundingBox>(*bounds); });
                    return answered;
                };
                const auto flagged = [&](rasm_rhino_pipeline_stage_flags Pipeline::* stages) { return held != nullptr && magic_enum::enum_flags_test((*held).*stages, stage); };
                const auto observer = flagged(&Pipeline::observed) ? std::optional<const Pipeline&>{*held} : std::nullopt;
                const auto observe = [&] -> Result {
                    const auto observed = boost::scope::make_scope_success([&] { std::ranges::for_each(observer, raise); });
                    return std::invoke(base);
                };
                return flagged(&Pipeline::replaced) ? static_cast<Result>(raise(*held)) : observe();
            });
    }

    std::reference_wrapper<Slot> slot_;
};

class Mode_profile final : public CRhinoProfileContext {
public:
    explicit Mode_profile(const ON_UUID& id, std::vector<Profile_row> source = {})
        : CRhinoProfileContext{cl_global_current_user}, root_{root_of(id)} {
        std::ranges::for_each(source, [this](Profile_row& row) { rows_.insert_or_assign(rows_.end(), std::move(row.key), std::move(row.value)); });
    }

    using CRhinoProfileContext::LoadProfileString;
    using CRhinoProfileContext::SaveProfileString;

    auto GetNewIterator(const wchar_t*) -> CRhinoProfileContextIterator* override { return nullptr; }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const char* value) const -> bool override { return SaveProfileString(section, key, ON_wString{value}.Array()); }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const wchar_t* value) const -> bool override {
        const auto name = name_of(section == nullptr ? L"" : section, key == nullptr ? std::nullopt : std::optional<std::wstring_view>{key});
        std::ranges::for_each(name, [&](const Profile_key<std::wstring_view>& held) {
            rows_.insert_or_assign(rows_.lower_bound(held), Profile_key<std::wstring>{.section = std::wstring{held.section}, .name = std::wstring{held.name}}, ON_wString{value});
        });
        return name.has_value();
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        const auto held =
            name_of(section == nullptr ? L"" : section, key == nullptr ? std::nullopt : std::optional<std::wstring_view>{key}).and_then([this](const Profile_key<std::wstring_view>& name) {
                const auto found = rows_.find(name);
                return values::borrowed(found == rows_.end() ? nullptr : &found->second);
            });
        std::ranges::for_each(held, [&value](const ON_wString& text) { value = text; });
        return held.has_value();
    }

    auto read(std::invocable<std::span<const rasm_rhino_mode_row>> auto receive) const -> void {
        values::Text_rows texts;
        const auto rows = rows_ | std::views::transform([&texts](const auto& pair) {
            const auto& [key, value] = pair;
            return rasm_rhino_mode_row{.section = texts.view(key.section), .key = texts.view(key.name), .value = texts.view(value)};
        }) | std::ranges::to<std::vector>();
        receive(rows);
    }

private:
    static auto root_of(const ON_UUID& id) -> std::wstring {
        ON_wString uuid;
        return std::wstring{section_root} + L'\\' + ON_UuidToString(id, uuid);
    }

    auto name_of(std::wstring_view path, std::optional<std::wstring_view> key) const -> std::optional<Profile_key<std::wstring_view>> {
        const bool rooted = key.has_value() && path.starts_with(root_);
        const auto suffix = path.substr(rooted ? root_.size() : 0U);
        return rooted && (suffix.empty() || suffix.front() == L'\\') ? std::optional{Profile_key<std::wstring_view>{.section = suffix.substr(suffix.empty() ? 0U : 1U), .name = *key}} : std::nullopt;
    }

    std::wstring root_;
    mutable std::flat_map<Profile_key<std::wstring>, ON_wString, std::less<>> rows_;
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
        return slot.identity.emplace(
            values::Process_slots<std::optional<ON_ClassId>>::slot_for(id)->emplace(name.c_str(), ON_CLASS_RTTI(CRhinoDisplayPipeline_OGL).ClassName(), creators[index], ON_UuidToString(id, text)));
    };
    return slot.identity ? *slot.identity : claim();
}

// --- [SETTINGS]

auto pipeline_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayPipeline>, values::Rhino_error> {
    return values::present(viewport.DisplayPipeline(), values::Rhino_error::missing);
}

auto engine_of(const CRhinoViewport& viewport) -> std::expected<std::reference_wrapper<CRhinoDisplayEngine>, values::Rhino_error> {
    return pipeline_of(viewport).and_then([](const CRhinoDisplayPipeline& pipeline) static { return values::present(pipeline.Engine(), values::Rhino_error::declined); });
}

constexpr std::array fields{
    Field{
        .flag = rasm_rhino_viewport_flags_objects,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings&) static {
                return values::build_from([](CRhinoDisplayPipeline& pipeline, const ObjectArray& listed) static { pipeline.SetCustomDrawList(listed); },
                    pipeline_of(viewport),
                    values::elements_of(settings.objects, settings.object_count)
                        .and_then([](std::span<const rasm_rhino_object> stated) static { return values::traverse(stated, values::object_of); })
                        .and_then([](const std::vector<std::reference_wrapper<const CRhinoObject>>& found) static {
                            return values::simple_array_of(found, [](const CRhinoObject& object) static { return &object; });
                        }));
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings&) static { return pipeline_of(viewport).transform([](CRhinoDisplayPipeline& pipeline) static { pipeline.SetCustomDrawList(ObjectArray{}); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_level_of_detail,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings&) static {
                return pipeline_of(viewport).and_then(
                    [&settings](CRhinoDisplayPipeline& pipeline) { return values::require(pipeline.SetLevelOfDetail(settings.level_of_detail), values::Rhino_error::declined); });
            },
        .restore = [](CRhinoViewport& viewport, const Settings&) static { return pipeline_of(viewport).transform([](CRhinoDisplayPipeline& pipeline) static { pipeline.ResetLevelOfDetail(); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_samples,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return engine_of(viewport).and_then([&](CRhinoDisplayEngine& engine) {
                    held.samples = engine.GetMultiSampleMode();
                    return values::require(engine.SetMultiSampleMode(settings.samples), values::Rhino_error::declined);
                });
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings& held) static { return engine_of(viewport).transform([&held](CRhinoDisplayEngine& engine) { engine.SetMultiSampleMode(held.samples); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_model_pose,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.model_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetModelXform(held.model_pose);
                    viewport.SetModelXform(pose);
                });
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetModelXform(held.model_pose); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_marked_pose,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return values::check(std::bit_cast<ON_Xform>(settings.marked_pose)).transform([&](const ON_Xform& pose) {
                    viewport.GetMarkedObjectXform(&held.mark, held.marked_pose);
                    viewport.SetMarkedObjectXform(settings.mark, pose);
                });
            },
        .restore = [](CRhinoViewport& viewport,
                       const Settings& held) static { return std::expected<void, values::Rhino_error>{}.transform([&] { viewport.SetMarkedObjectXform(held.mark, held.marked_pose); }); }
    },
    Field{
        .flag = rasm_rhino_viewport_flags_frame_rate,
        .apply =
            [](CRhinoViewport& viewport, const rasm_rhino_viewport_settings& settings, Settings& held) static {
                return values::build_from(
                    [&](CRhinoDisplayPipeline& pipeline, double rate) {
                        held.frame_rate = pipeline.m_dDesiredFrameRate;
                        held.downgrade = pipeline.DynamicDisplayDowngradeEnabled();
                        pipeline.EnableDynamicDisplayDowngrade(settings.downgrade);
                        return values::require(pipeline.SetDesiredFrameRate(rate), values::Rhino_error::declined);
                    },
                    pipeline_of(viewport),
                    values::positive(settings.frame_rate));
            },
        .restore = [](CRhinoViewport& viewport, const Settings& held) static {
            return pipeline_of(viewport).and_then([&held](CRhinoDisplayPipeline& pipeline) {
                pipeline.EnableDynamicDisplayDowngrade(held.downgrade);
                return values::require(pipeline.SetDesiredFrameRate(held.frame_rate), values::Rhino_error::declined);
            });
        }
    }
};

// --- [MODES]

auto mode_of(rasm_rhino_uuid mode) -> std::expected<std::reference_wrapper<DisplayAttrsMgrListDesc>, values::Rhino_error> {
    return values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(mode)), values::Rhino_error::missing);
}

auto row_of(const rasm_rhino_mode_row& row) -> std::expected<Profile_row, values::Rhino_error> {
    return values::build_from(
        [](const ON_wString& section, const ON_wString& key, ON_wString value) static {
            return Profile_row{.key = {.section = static_cast<const wchar_t*>(section), .name = static_cast<const wchar_t*>(key)}, .value = std::move(value)};
        },
        values::wide_text(row.section),
        values::wide_text(row.key),
        values::wide_text(row.value));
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
    const auto id = std::bit_cast<ON_UUID>(pipeline.id);
    const ON_ClassId* const existing = ON_ClassId::ClassId(id);
    const auto slot = std::ranges::find_if(Slot::table, [existing](const Slot& held) { return held.identity ? &*held.identity == existing : existing == nullptr; });
    const auto vacant = [&] { return slot->gate.run([&] { return slot->registered.expired(); }); };
    return values::build_from(
        [&](const ON_wString& name, rasm_rhino_pipeline_stage_flags replaced, rasm_rhino_pipeline_stage_flags observed) {
            return state.pipelines.add([&](rasm_rhino_handle) {
                const ON_ClassId& identity = identity_of(*slot, static_cast<std::size_t>(std::ranges::distance(Slot::table.begin(), slot)), id);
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
            .and_then([&] { return values::require(slot != Slot::table.end(), existing == nullptr ? values::Rhino_error::out_of_memory : values::Rhino_error::declined); })
            .and_then([&] { return values::require(vacant(), values::Rhino_error::declined); })
            .and_then([&] { return values::wide_text(pipeline.name); }),
        values::flag_set_of(pipeline.replaced),
        values::flag_set_of(pipeline.observed));
}

// --- [SETTINGS]

Settings::~Settings() {
    values::contain([this] {
        std::ranges::for_each(values::borrowed(CRhinoViewport::FromViewportId(viewport)), [this](CRhinoViewport& shown) {
            std::ranges::for_each(
                fields | std::views::filter([this](const Field& field) { return magic_enum::enum_flags_test(applied, field.flag); }), [&](const Field& field) { return field.restore(shown, *this); });
        });
    });
}

auto apply_settings(State& state, const rasm_rhino_viewport_settings& settings) -> std::expected<rasm_rhino_handle, values::Rhino_error> {
    using magic_enum::bitwise_operators::operator|;
    return values::build_from(
        [&](rasm_rhino_viewport_flags flags, CRhinoViewport& viewport) {
            auto held = std::make_unique<Settings>(viewport.ViewportId());
            return values::each(fields | std::views::filter([flags](const Field& field) { return magic_enum::enum_flags_test(flags, field.flag); }), [&](const Field& field) {
                return field.apply(viewport, settings, *held).transform([&] { held->applied = held->applied | field.flag; });
            }).and_then([&] { return state.settings.add([&held](rasm_rhino_handle) { return std::move(held); }); });
        },
        values::flag_set_of(settings.flags),
        values::present(CRhinoViewport::FromViewportId(std::bit_cast<ON_UUID>(settings.viewport)), values::Rhino_error::missing));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_mode_rows_read(rasm_rhino_uuid mode, bool factory, rasm_rhino_rows rows) noexcept {
    return values::boundary(
        [=](const auto&) {
            return mode_of(mode).and_then([&](const DisplayAttrsMgrListDesc& live) {
                DisplayAttrsMgrListDesc held{live};
                return values::require(!factory || held.GetBuiltInDefaults(held), values::Rhino_error::missing)
                    .and_then([&] { return values::present(held.m_pAttrs, values::Rhino_error::missing); })
                    .and_then([&](const CDisplayPipelineAttributes& attrs) {
                        Mode_profile profile{attrs.Id()};
                        return values::require(held.SaveProfile(section_root, profile), values::Rhino_error::declined).transform([&] {
                            profile.read([&](std::span<const rasm_rhino_mode_row> read) { values::deliver(rows, read); });
                        });
                    });
            });
        },
        values::borrowed(rows.receive));
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_rows_write(rasm_rhino_uuid mode, const rasm_rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return mode_of(mode).and_then([&](const DisplayAttrsMgrListDesc& live) {
            DisplayAttrsMgrListDesc held{live};
            return values::present(held.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attrs) {
                return values::elements_of(rows, count)
                    .and_then([](std::span<const rasm_rhino_mode_row> taken) static { return values::traverse(taken, row_of); })
                    .and_then([&](std::vector<Profile_row> decoded) {
                        Mode_profile profile{attrs.Id(), std::move(decoded)};
                        held.LoadProfile(section_root, profile, live);
                        return values::require(CRhinoDisplayAttrsMgr::UpdateAttributes(held), values::Rhino_error::declined);
                    });
            });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_identity_set(rasm_rhino_uuid mode, rasm_rhino_uuid id, bool persistent) noexcept {
    return values::boundary([=] {
        return values::require(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(id)) == nullptr, values::Rhino_error::declined)
            .and_then([mode] { return mode_of(mode); })
            .and_then([&](DisplayAttrsMgrListDesc& live) {
                return values::present(live.m_pAttrs, values::Rhino_error::missing).transform([&](CDisplayPipelineAttributes& attributes) {
                    attributes.SetUuid(std::bit_cast<ON_UUID>(id));
                    live.m_bProfilePersistent = persistent;
                });
            });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_pipeline_read(rasm_rhino_uuid mode, rasm_rhino_uuid* pipeline) noexcept {
    return values::boundary(values::borrowed(pipeline), [mode] {
        return mode_of(mode).and_then([](const DisplayAttrsMgrListDesc& found) static {
            return values::present(found.m_pAttrs, values::Rhino_error::missing).transform([](const CDisplayPipelineAttributes& attributes) static {
                return std::bit_cast<rasm_rhino_uuid>(attributes.PipelineId());
            });
        });
    });
}

extern "C" rasm_rhino_status rasm_rhino_display_pipelines_reset(uint32_t document) noexcept {
    return values::boundary([document] { return values::document_of(document).transform(reset_views); });
}

}
