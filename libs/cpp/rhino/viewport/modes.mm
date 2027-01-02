#include "modes.h"

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <cstdint>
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
#include <type_traits>
#include <utility>
#include <vector>

#include <boost/scope/scope_success.hpp>
#include <magic_enum/magic_enum_flags.hpp>
#include <rhinoSdkChannelAttributes.h>

#include "data/outcomes/borrowed.hxx"
#include "data/outcomes/lookup.hxx"
#include "data/outcomes/overloaded.hxx"
#include "data/outcomes/requirements.hxx"
#include "data/outcomes/traversal.hxx"
#include "rhino/arguments.hxx"
#include "rhino/boundary.hxx"
#include "rhino/buffers.h"
#include "rhino/enumerations.hxx"
#include "rhino/errors.h"
#include "rhino/errors.hxx"
#include "rhino/geometry.h"
#include "rhino/geometry.hxx"
#include "rhino/identities.h"
#include "rhino/identities.hxx"
#include "rhino/pixels.hxx"
#include "rhino/registrations.hxx"
#include "rhino/text.hxx"
#include "rhino/threads.hxx"

#include "displays.hxx"

using data::outcomes::all;
using data::outcomes::borrowed;
using data::outcomes::build_from;
using data::outcomes::decode_optional;
using data::outcomes::each;
using data::outcomes::filled;
using data::outcomes::find;
using data::outcomes::One_of;
using data::outcomes::present;
using data::outcomes::require;
using data::outcomes::traverse;

namespace rhino::viewport {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

struct Slot {
    values::Unfair_lock gate{};
    std::optional<ON_ClassId> identity{};
    std::optional<std::weak_ptr<Pipeline>> registered{};

    [[clang::no_destroy]] static constinit std::array<Slot, 16> factories;
};

constinit decltype(Slot::factories) Slot::factories{};

}

struct Pipeline final : values::Live_registration {
    values::Registration<rhino_pipeline_callbacks> callbacks;
    std::reference_wrapper<Slot> slot;
    rhino_pipeline_stage_flags replaced;
    rhino_pipeline_stage_flags observed;
    std::optional<const ON_ClassId&> installed{};

    Pipeline(Slot& factory, values::Registration<rhino_pipeline_callbacks> registration, rhino_pipeline_stage_flags replaces, rhino_pipeline_stage_flags observes)
        : callbacks{std::move(registration)}, slot{factory}, replaced{replaces}, observed{observes} {}

    Pipeline(Pipeline&&) = delete("a display factory tracks its registration by address");
    auto operator=(Pipeline&&) -> Pipeline& = delete("a display factory tracks its registration by address");

    ~Pipeline() {
        values::contain([this] {
            std::ranges::for_each(installed, [](const ON_ClassId& registered) static {
                UnregisterDisplayPipeline(&registered);
                reset_pipelines();
            });
        });
        slot.get().gate.run([this] noexcept { slot.get().registered.reset(); });
    }
};

namespace {

// --- [MODES]

class Mode_profile final : public CRhinoProfileContext {
    struct Key {
        std::wstring section;
        std::wstring entry;
        auto operator<=>(const Key&) const -> std::strong_ordering = default;
    };

public:
    explicit Mode_profile(const ON_UUID& id)
        : CRhinoProfileContext{cl_global_current_user}, root_{ON_AddIdSuffixToString(CRhinoDisplayAttrsMgr::ProfileSection(), L"\\", id).Array()} {}

    using CRhinoProfileContext::LoadProfileString;
    using CRhinoProfileContext::SaveProfileString;

    auto GetNewIterator(const wchar_t*) -> CRhinoProfileContextIterator* override { return nullptr; }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const char* value) const -> bool override { return SaveProfileString(section, key, ON_wString{value}.Array()); }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const wchar_t* value) const -> bool override {
        const auto name = key_of(borrowed(section), borrowed(key));
        return name.transform([&](const Key& held) { return rows_.insert_or_assign(held, ON_wString{value}); }).has_value();
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        const auto name = key_of(borrowed(section), borrowed(key));
        const auto held = name.and_then([this](const Key& wanted) { return find(rows_, wanted); });
        std::ranges::for_each(held, [&value](const ON_wString& text) { value = text; });
        return held.has_value();
    }

    auto hold(const DisplayAttrsMgrListDesc& mode, const CDisplayPipelineAttributes& attributes) -> std::expected<void, values::Rhino_error> {
        return require(mode.SaveProfile(CRhinoDisplayAttrsMgr::ProfileSection(), *this), values::Rhino_error::declined).transform([&] {
            rows_.insert_or_assign(Key{.section = {}, .entry = L"Name"}, ON_wString{attributes.EnglishName()});
        });
    }

    auto read(const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error> {
        values::Text_rows texts;
        return traverse(rows_, [&texts](const auto& row) {
            const auto& [name, value] = row;
            return build_from([](rhino_text section, rhino_text key, rhino_text text) static { return rhino_mode_row{.section = section, .key = key, .value = text}; },
                texts.try_view(name.section),
                texts.try_view(name.entry),
                texts.try_view(value));
        }).and_then([&receiver](const auto& rows) { return values::answer(receiver, rows); });
    }

    auto write(std::span<const rhino_mode_row> rows) -> std::expected<std::optional<int>, values::Rhino_error> {
        const auto replace = [this](bool lights_changed, const rhino_mode_row& row) {
            return build_from(
                [this, lights_changed](const ON_wString& section, const ON_wString& key, ON_wString value) {
                    Key name{.section = std::wstring{values::wide_view(section)}, .entry = std::wstring{values::wide_view(key)}};
                    const bool changed = lights_changed || (lamp(name) && find(rows_, name) != value);
                    rows_.insert_or_assign(std::move(name), std::move(value));
                    return changed;
                },
                values::terminated_text(row.section),
                values::terminated_text(row.key),
                values::terminated_text(row.value));
        };
        return data::outcomes::fold(rows, false, replace).and_then([this](bool changed) {
            const auto lighting = changed ? std::optional{root_ + L"\\Lighting"} : std::nullopt;
            return decode_optional(lighting, [this](const std::wstring& section) {
                return filled(0, values::Rhino_error::invalid, [&](int& count) { return LoadProfileInt(section.c_str(), L"LightCount", &count) && count >= 0; });
            });
        });
    }

private:
    static auto lamp(const Key& key) -> bool {
        constexpr std::wstring_view prefix = L"Light";
        const std::wstring_view entry = key.entry;
        return key.section == L"Lighting" && (entry == L"LightCount" || (entry.starts_with(prefix) && entry.size() > prefix.size() && entry[prefix.size()] >= L'0' && entry[prefix.size()] <= L'9'));
    }

    auto key_of(std::optional<const wchar_t&> section, std::optional<const wchar_t&> key) const -> std::optional<Key> {
        const std::wstring_view path = section ? std::wstring_view{&*section} : std::wstring_view{};
        const auto offset = root_.size();
        return key && path.starts_with(root_) && (path.size() == offset || path[offset] == L'\\')
                   ? std::optional{Key{.section = std::wstring{path.substr(std::min(path.size(), offset + 1U))}, .entry = &*key}}
                   : std::nullopt;
    }

    std::wstring root_;
    mutable std::flat_map<Key, ON_wString> rows_;
};

struct Mode_settings {
    std::shared_ptr<const CRhinoIsoDrawEffect> iso;
    double radius;
    int background;
    bool custom_meshes;
    bool post_gamma;

    static auto of(const CDisplayPipelineAttributes& attributes) -> Mode_settings {
        return {
            .iso = attributes.IsoDrawEffectSettings(),
            .radius = attributes.GetSSAORadiusMultiplier(),
            .background = attributes.BackgroundStyleOverride(),
            .custom_meshes = attributes.SupportsCustomRenderMeshes(),
            .post_gamma = attributes.m_customLinearWorkflowSettings.PostProcessGammaOn()
        };
    }

    auto operator==(const Mode_settings& other) const -> bool {
        return background == other.background && custom_meshes == other.custom_meshes && post_gamma == other.post_gamma && std::strong_order(radius, other.radius) == 0
               && (iso == other.iso || (iso && other.iso && *iso == *other.iso));
    }

    auto apply(CDisplayPipelineAttributes& attributes) const -> void {
        auto effect = iso;
        attributes.SetIsoDrawEffectSettings(effect);
        attributes.SetSSAORadiusMultiplier(radius);
        attributes.SetBackgroundStyleOverride(background);
        attributes.SetSupportsCustomRenderMeshes(custom_meshes);
        attributes.m_customLinearWorkflowSettings.SetPostProcessGammaOn(post_gamma);
    }
};

struct Runtime_appearance {
    explicit Runtime_appearance(const CDisplayPipelineAttributes& attributes)
        : settings_{Mode_settings::of(attributes)}, dither_{attributes.GetDitherTransparencyEffectAmount()} {
        attributes.GetColorFadeEffect(fade_color_, fade_amount_);
        attributes.GetDiagonalHatchEffect(hatch_strength_, hatch_width_);
    }

    auto operator==(const Runtime_appearance& other) const -> bool {
        return fade_color_ == other.fade_color_ && std::strong_order(fade_amount_, other.fade_amount_) == 0 && std::strong_order(dither_, other.dither_) == 0
               && std::strong_order(hatch_strength_, other.hatch_strength_) == 0 && std::strong_order(hatch_width_, other.hatch_width_) == 0 && settings_ == other.settings_;
    }

    auto apply(CDisplayPipelineAttributes& attributes) const -> void {
        settings_.apply(attributes);
        attributes.SetColorFadeEffect(fade_color_, fade_amount_);
        attributes.SetDitherTransparencyEffect(dither_);
        attributes.SetDiagonalHatchEffect(hatch_strength_, hatch_width_);
    }

private:
    Mode_settings settings_;
    ON_Color fade_color_;
    float fade_amount_{};
    float dither_;
    float hatch_strength_{};
    float hatch_width_{};
};

// --- [PIPELINES]

class Staged_pipeline final : public CRhinoDisplayPipeline_OGL {
public:
    explicit Staged_pipeline(Slot& slot) noexcept
        : identity_{*slot.identity}, registration_{slot.gate.run([&slot] { return slot.registered.value_or(std::weak_ptr<Pipeline>{}); })} {}

    auto ClassId() const -> const ON_ClassId* override { return &identity_.get(); }

    auto InitFrameBuffer() -> bool override {
        return staged(rhino_pipeline_stage_flags_frame_buffer, [this] { return CRhinoDisplayPipeline_OGL::InitFrameBuffer(); });
    }

    auto CalcBoundingBox(ON_BoundingBox& box) -> bool override {
        return staged(rhino_pipeline_stage_flags_bounding_box, [&] { return CRhinoDisplayPipeline_OGL::CalcBoundingBox(box); }, box);
    }

    auto CalcClippingPlanes(ClippingInfo& clipping) -> bool override {
        return staged(rhino_pipeline_stage_flags_clipping_planes, [&] { return CRhinoDisplayPipeline_OGL::CalcClippingPlanes(clipping); });
    }

    auto SetupFrustum(const ClippingInfo& clipping) -> bool override {
        return staged(rhino_pipeline_stage_flags_frustum, [&] { return CRhinoDisplayPipeline_OGL::SetupFrustum(clipping); });
    }

    auto SetupLighting() -> bool override {
        return staged(rhino_pipeline_stage_flags_lighting, [this] { return CRhinoDisplayPipeline_OGL::SetupLighting(); });
    }

    auto DrawBackground() -> bool override {
        return staged(rhino_pipeline_stage_flags_background, [this] { return CRhinoDisplayPipeline_OGL::DrawBackground(); });
    }

    auto DrawMiddleground() -> bool override {
        return staged(rhino_pipeline_stage_flags_middleground, [this] { return CRhinoDisplayPipeline_OGL::DrawMiddleground(); });
    }

    auto DrawForeground() -> bool override {
        return staged(rhino_pipeline_stage_flags_foreground, [this] { return CRhinoDisplayPipeline_OGL::DrawForeground(); });
    }

    auto DrawOverlays() -> void override {
        staged(rhino_pipeline_stage_flags_overlays, [this] { CRhinoDisplayPipeline_OGL::DrawOverlays(); });
    }

    auto PostProcessFrameBuffer() -> bool override {
        return staged(rhino_pipeline_stage_flags_post_process, [this] { return CRhinoDisplayPipeline_OGL::PostProcessFrameBuffer(); });
    }

    auto ShowFrameBuffer(HDC context) -> bool override {
        return staged(rhino_pipeline_stage_flags_show, [&] { return CRhinoDisplayPipeline_OGL::ShowFrameBuffer(context); });
    }

private:
    template <std::invocable Base, typename Result = std::invoke_result_t<Base&>>
        requires One_of<Result, bool, void>
    auto staged(rhino_pipeline_stage_flags stage, Base base, std::optional<ON_BoundingBox&> box = std::nullopt) noexcept -> Result {
        return values::contain([] static { return Result(); },
            [&] -> Result {
                const values::Protected_region region;
                const auto held = registration_.lock();
                const auto dispatch = [&] {
                    auto bounds = box.transform([](const ON_BoundingBox& stated) static { return std::bit_cast<rhino_bounding_box>(stated); });
                    return held->callbacks.ask(rhino_pipeline_stage{.pipeline = this, .bounds = bounds ? &*bounds : nullptr, .stage = stage, .reserved = 0U}).transform([&] {
                        std::ranges::for_each(box, [&bounds](ON_BoundingBox& stated) { stated = std::bit_cast<ON_BoundingBox>(*bounds); });
                    });
                };
                const bool active = held && held->active();
                const auto flagged = [&](rhino_pipeline_stage_flags Pipeline::* stages) { return active && magic_enum::enum_flags_test((*held).*stages, stage); };
                const auto observe = [&] -> Result {
                    const auto observed = boost::scope::make_scope_success([&] { values::contain(dispatch); }, flagged(&Pipeline::observed));
                    return std::invoke(base);
                };
                return flagged(&Pipeline::replaced) ? static_cast<Result>(dispatch().has_value()) : observe();
            });
    }

    std::reference_wrapper<const ON_ClassId> identity_;
    std::weak_ptr<Pipeline> registration_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mode_of(const rhino_uuid& mode) -> std::expected<std::reference_wrapper<DisplayAttrsMgrListDesc>, values::Rhino_error> {
    return values::require_main_thread().and_then([&mode] { return present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(mode)), values::Rhino_error::missing); });
}

auto built_in_defaults(DisplayAttrsMgrListDesc& source) -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    return filled(DisplayAttrsMgrListDesc{}, values::Rhino_error::missing, [&](DisplayAttrsMgrListDesc& defaults) { return source.GetBuiltInDefaults(defaults); });
}

// --- [APPEARANCE]

auto adopt_appearance(DisplayAttrsMgrListDesc& target, const DisplayAttrsMgrListDesc& source) -> std::expected<void, values::Rhino_error> {
    return build_from(
        [&](CDisplayPipelineAttributes& current, const CDisplayPipelineAttributes& appearance) {
            const auto [id, name] = std::pair{current.Id(), current.Name()};
            current = appearance;
            current.SetUuid(id);
            current.SetName(name);
            target.m_bSupportsShadeCmd = source.m_bSupportsShadeCmd;
            target.m_bSupportsShading = source.m_bSupportsShading;
            target.m_bAllowObjectAssignment = source.m_bAllowObjectAssignment;
            target.m_bShadedPipelineRequired = source.m_bShadedPipelineRequired;
            target.m_bWireframePipelineRequired = source.m_bWireframePipelineRequired;
            target.m_bPipelineLocked = source.m_bPipelineLocked;
            target.m_bSupportsStereo = source.m_bSupportsStereo;
        },
        values::display_attributes_of(target),
        values::display_attributes_of(source));
}

auto equal_lights(const ON_ObjectArray<ON_Light>& current, const ON_ObjectArray<ON_Light>& target) -> std::expected<bool, values::Rhino_error> {
    const auto difference = [](const ON_Light& prior, const ON_Light& next) static {
        const auto write = [](const ON_Light& light) static { return [&light](ON_BinaryArchive& archive) { return require(archive.WriteObject(light), values::Rhino_error::failed); }; };
        const auto equal = values::with_archive(write(prior), [&](auto left) {
            return values::with_archive(
                write(next), [&](auto right) -> std::expected<bool, values::Rhino_error> { return prior.m_bShadowIntensityFixed == next.m_bShadowIntensityFixed && std::ranges::equal(left, right); });
        });
        return equal && *equal ? std::nullopt : std::optional{equal};
    };
    auto differences = std::views::zip_transform(difference, current, target) | std::views::join;
    return current.Count() == target.Count() ? borrowed(differences.begin(), differences.end()).value_or(true) : std::expected<bool, values::Rhino_error>{false};
}

auto publish_payload(CDisplayPipelineAttributes& current, const CDisplayPipelineAttributes& target) -> std::expected<rhino_mode_publication, values::Rhino_error> {
    const Runtime_appearance appearance{target};
    const bool runtime_changed = Runtime_appearance{current} != appearance;
    const bool rendering_changed = current.DynamicRangeQuality() != target.DynamicRangeQuality() || current.SurfaceColorWriting() != target.SurfaceColorWriting();
    return equal_lights(current.m_Lights, target.m_Lights).transform([&](bool same_lights) {
        const auto edit = [&](bool due) { return borrowed(due ? &current : nullptr); };
        std::ranges::for_each(edit(!same_lights), [&](CDisplayPipelineAttributes& held) { held.m_Lights = ON_ObjectArray<ON_Light>{target.m_Lights}; });
        std::ranges::for_each(edit(runtime_changed), std::bind_front(&Runtime_appearance::apply, std::cref(appearance)));
        std::ranges::for_each(edit(rendering_changed), [&](CDisplayPipelineAttributes& held) {
            held.SetDynamicRangeQuality(target.DynamicRangeQuality());
            held.EnableSurfaceColorWriting(target.SurfaceColorWriting());
        });
        const auto changed = [] static {
            CRhinoDisplayAttrsMgr::SetIsModified(true);
            return rhino_mode_publication_payload;
        };
        return !same_lights || runtime_changed || rendering_changed ? changed() : rhino_mode_publication_unchanged;
    });
}

auto publish(const DisplayAttrsMgrListDesc& description) -> std::expected<rhino_mode_publication, values::Rhino_error> {
    return values::display_attributes_of(description).and_then([&](const CDisplayPipelineAttributes& target) {
        const auto id = std::bit_cast<rhino_uuid>(target.Id());
        const auto update = [&] { return require(CRhinoDisplayAttrsMgr::UpdateAttributes(description), values::Rhino_error::declined).transform([] static { return rhino_mode_publication_host; }); };
        return mode_of(id).and_then([&](const DisplayAttrsMgrListDesc& live) {
            return values::display_attributes_of(live).and_then([&](CDisplayPipelineAttributes& current) {
                const auto prior = current.PipelineId();
                return (live == description ? publish_payload(current, target) : update()).and_then([&](rhino_mode_publication publication) {
                    return values::display_attributes_of(id).transform([&](const CDisplayPipelineAttributes& next) {
                        const auto refresh = [&] {
                            const bool updated = publication == rhino_mode_publication_host && next.PipelineId() == prior;
                            reset_pipelines(borrowed<const CRhinoDoc>(updated ? RhinoApp().ActiveDoc() : nullptr));
                            return publication;
                        };
                        return publication == rhino_mode_publication_unchanged ? publication : refresh();
                    });
                });
            });
        });
    });
}

}

auto Displays::release(rhino_handle handle) noexcept -> std::expected<void, values::Rhino_error> {
    return handle.pool == drawings.serial()    ? drawings.remove(handle)
           : handle.pool == pipelines.serial() ? pipelines.take(handle).transform(values::Live_registration::retire)
           : handle.pool == renders.serial()   ? renders.remove(handle)
                                               : settings.take(handle).and_then(restore_settings);
}

extern "C" rhino_status rhino_display_mode_publish(const DisplayAttrsMgrListDesc* description, rhino_mode_publication* publication) noexcept {
    return values::boundary(borrowed(publication), publish, borrowed(description));
}

// --- [LIGHTS]

namespace {

auto light_id(const ON_Light& light, std::optional<const ON_Light&> prior) -> std::expected<ON_UUID, values::Rhino_error> {
    const auto assigned = [prior] { return prior && !ON_UuidIsNil(prior->m_light_id) ? prior->m_light_id : ON_CreateId(); };
    return require(light.IsValid(), values::Rhino_error::invalid).transform([&] { return ON_UuidIsNil(light.m_light_id) ? assigned() : light.m_light_id; });
}

auto replace_lights(CDisplayPipelineAttributes& attributes, std::span<const ON_Light* const> entries) -> std::expected<void, values::Rhino_error> {
    ON_ObjectArray<ON_Light> lights;
    const auto append = [&](const ON_Light* entry) {
        return present(entry, values::Rhino_error::invalid).and_then([&](const ON_Light& light) {
            return light_id(light, borrowed<const ON_Light>(attributes.m_Lights.At(lights.Count()))).transform([&](const ON_UUID& id) {
                auto& copy = lights.AppendNew();
                copy = light;
                copy.m_light_id = id;
            });
        });
    };
    return require(entries.empty() || lights.Reserve(entries.size()) != nullptr, values::Rhino_error::out_of_memory).and_then([&] { return each(entries, append); }).transform([&] {
        attributes.m_Lights = std::move(lights);
    });
}

// --- [ROWS]

auto overlay_rows(DisplayAttrsMgrListDesc& draft, std::span<const rhino_mode_row> rows) -> std::expected<void, values::Rhino_error> {
    DisplayAttrsMgrListDesc defaults{draft};
    return values::display_attributes_of(defaults).and_then([&](CDisplayPipelineAttributes& basis) {
        Mode_profile profile{basis.Id()};
        return profile.hold(defaults, basis).and_then([&] { return profile.write(rows); }).and_then([&](std::optional<int> count) {
            auto preserved = std::move(basis.m_Lights);
            basis.m_Lights.Empty();
            const Runtime_appearance runtime{basis};
            const bool persistent = draft.m_bProfilePersistent;
            draft.LoadProfile(CRhinoDisplayAttrsMgr::ProfileSection(), profile, defaults);
            draft.m_bProfilePersistent = persistent;
            return require(draft.m_pAttrs != nullptr && draft.m_pAttrs->Id() == basis.Id(), values::Rhino_error::mismatched).and_then([&] {
                runtime.apply(*draft.m_pAttrs);
                auto& loaded = draft.m_pAttrs->m_Lights;
                const auto merge = [&](int index) {
                    auto& light = loaded[index];
                    const auto prior = ON_UuidIsNil(light.m_light_id) ? std::nullopt : find(preserved, light.m_light_id, &ON_Light::m_light_id);
                    const auto relight = [&light](const ON_Light& original) {
                        const auto [direction, diffuse, specular] = std::tuple{light.Direction(), light.Diffuse(), light.Specular()};
                        light = original;
                        light.SetDirection(direction);
                        light.SetDiffuse(diffuse);
                        light.SetSpecular(specular);
                        return require(light.IsValid(), values::Rhino_error::invalid);
                    };
                    return prior ? relight(*prior) : light_id(light, borrowed<const ON_Light>(preserved.At(index))).transform([&light](const ON_UUID& id) { light.m_light_id = id; });
                };
                return count ? require(loaded.Count() == *count, values::Rhino_error::mismatched).and_then([&] { return each(std::views::indices(*count), merge); })
                             : all<values::Rhino_error>().transform([&] { loaded = std::move(preserved); });
            });
        });
    });
}

// --- [SETTINGS]

auto iso_of(const CRhinoIsoDrawEffect& effect) -> rhino_mode_iso {
    rhino_mode_iso iso{
        .point = std::bit_cast<rhino_point>(effect.GetPoint()),
        .direction = std::bit_cast<rhino_vector>(effect.GetDirection()),
        .gap_size = effect.GapSize(),
        .falloff = effect.Falloff(),
        .rotation_radians = effect.RotationRadians(),
        .gap_color = {.argb = values::argb_of(effect.GapColor())},
        .mode = static_cast<std::int32_t>(effect.DrawMode()),
        .frequency = effect.Frequency(),
        .used_band_count = effect.UsedBandCount(),
        .bands = {},
        .discard_gap = effect.DiscardGap(),
        .reserved = {}
    };
    std::ranges::transform(
        std::views::indices(static_cast<int>(std::size(iso.bands))), std::ranges::begin(iso.bands), [&effect](int band) { return rhino_color{.argb = values::argb_of(effect.GetBandColor(band))}; });
    return iso;
}

auto settings_of(const CDisplayPipelineAttributes& attributes) -> rhino_mode_settings {
    const auto settings = Mode_settings::of(attributes);
    return {
        .ssao_radius_multiplier = settings.radius,
        .iso = borrowed(settings.iso.get()).transform(iso_of).value_or(rhino_mode_iso{}),
        .background_style = settings.background,
        .has_iso = settings.iso != nullptr,
        .custom_render_meshes = settings.custom_meshes,
        .post_gamma = settings.post_gamma
    };
}

auto effect_of(const rhino_mode_iso& iso, const std::shared_ptr<const CRhinoIsoDrawEffect>& prior) -> std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error> {
    const auto point = values::point_of(iso.point);
    const auto direction = values::check(std::bit_cast<ON_3dVector>(iso.direction));
    const auto set = [&](IsoDrawMode mode) -> std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error> {
        auto effect = prior ? std::make_shared<CRhinoIsoDrawEffect>(*prior) : std::make_shared<CRhinoIsoDrawEffect>();
        effect->SetDrawMode(mode);
        effect->SetFrequency(iso.frequency);
        effect->SetPoint(*point);
        effect->SetDirection(*direction);
        effect->SetGapColor(values::color_of(iso.gap_color));
        effect->SetGapSize(iso.gap_size);
        effect->SetFalloff(iso.falloff);
        effect->SetRotation(iso.rotation_radians);
        effect->SetDiscardGap(iso.discard_gap);
        const auto placed = each(std::views::indices(iso.used_band_count),
            [&](std::int32_t band) { return require(effect->SetBandColor(band, values::color_of(std::span{iso.bands}[static_cast<std::size_t>(band)])), values::Rhino_error::declined); });
        return placed
            .and_then([&] {
                effect->SetUsedBandCount(iso.used_band_count);
                return require(effect->UsedBandCount() == iso.used_band_count, values::Rhino_error::declined);
            })
            .transform([&] { return std::shared_ptr<const CRhinoIsoDrawEffect>{std::move(effect)}; });
    };
    const auto bounds = require(
        std::in_range<std::underlying_type_t<IsoDrawMode>>(iso.mode) && iso.used_band_count >= 0 && std::cmp_less_equal(iso.used_band_count, std::size(iso.bands)), values::Rhino_error::out_of_range);
    return all(bounds, point, direction, values::valid(iso.gap_size), values::valid(iso.falloff), values::valid(iso.rotation_radians))
        .and_then([&] { return values::enumerator_of(static_cast<IsoDrawMode>(iso.mode)); })
        .and_then(set);
}

auto apply_settings(CDisplayPipelineAttributes& attributes, const rhino_mode_settings& settings) -> std::expected<void, values::Rhino_error> {
    const auto effect = settings.has_iso ? effect_of(settings.iso, attributes.IsoDrawEffectSettings()) : std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error>{};
    const auto background = require(settings.background_style >= -1 && settings.background_style <= 3, values::Rhino_error::out_of_range);
    return all(effect, values::valid(settings.ssao_radius_multiplier), background).transform([&] {
        Mode_settings{
            .iso = *effect, .radius = settings.ssao_radius_multiplier, .background = settings.background_style, .custom_meshes = settings.custom_render_meshes, .post_gamma = settings.post_gamma
        }
            .apply(attributes);
    });
}

// --- [DESCRIPTIONS]

auto read_mode(const DisplayAttrsMgrListDesc& mode, std::optional<rhino_mode_settings&> settings, const rhino_rows& rows, const rhino_rows& lights) -> std::expected<void, values::Rhino_error> {
    return values::display_attributes_of(mode).and_then([&](const CDisplayPipelineAttributes& attributes) {
        const auto snapshot = [&attributes] {
            return values::Geometry_rows<rhino_uuid, ON_Light>{
                .rows = attributes.m_Lights | std::views::transform([](const ON_Light& light) static { return std::bit_cast<rhino_uuid>(light.m_light_id); }) | std::ranges::to<std::vector>(),
                .geometry = attributes.m_Lights | std::views::transform([](const ON_Light& light) static { return std::make_unique<ON_Light>(light); }) | std::ranges::to<std::vector>()
            };
        };
        auto copies = lights.receive != nullptr ? std::optional{snapshot()} : std::nullopt;
        std::ranges::for_each(settings, [&attributes](rhino_mode_settings& read) { read = settings_of(attributes); });
        return each(values::receiver_of(rows), [&](const rhino_rows& receiver) {
            Mode_profile profile{attributes.Id()};
            return profile.hold(mode, attributes).and_then([&] { return profile.read(receiver); });
        }).and_then([&] { return copies ? values::answer(lights, *std::move(copies)) : all<values::Rhino_error>(); });
    });
}

auto edit_mode(DisplayAttrsMgrListDesc& description, const rhino_mode_edit& edit) -> std::expected<void, values::Rhino_error> {
    DisplayAttrsMgrListDesc draft{description};
    const auto stated = borrowed(edit.appearance);
    const auto adopt = [&] { return stated ? adopt_appearance(draft, *stated) : built_in_defaults(draft).and_then(std::bind_front(adopt_appearance, std::ref(draft))); };
    const auto set = [&] { return values::display_attributes_of(draft).and_then([&](CDisplayPipelineAttributes& attributes) { return apply_settings(attributes, *edit.settings); }); };
    const auto light = [&] {
        return build_from(replace_lights, values::display_attributes_of(draft), require(std::in_range<int>(edit.light_count), values::Rhino_error::out_of_range).and_then([&] {
            return values::elements_of(edit.lights, edit.light_count);
        }));
    };
    const auto overlay = [&] { return values::elements_of(edit.rows, edit.row_count).and_then(std::bind_front(overlay_rows, std::ref(draft))); };
    const auto when = [](bool due, auto change) { return due ? change() : all<values::Rhino_error>(); };
    return require(!stated || !edit.built_in_appearance, values::Rhino_error::invalid)
        .and_then([&] { return when(stated || edit.built_in_appearance, adopt); })
        .and_then([&] { return when(edit.settings != nullptr, set); })
        .and_then([&] { return when(edit.replaces_lights, light); })
        .and_then([&] { return when(edit.row_count != 0U, overlay); })
        .transform([&] { description = draft; });
}

}

extern "C" rhino_status rhino_display_mode_read(const DisplayAttrsMgrListDesc* description, rhino_mode_settings* _Nullable settings, rhino_rows rows, rhino_rows lights) noexcept {
    std::ranges::fill(borrowed(settings), rhino_mode_settings{});
    return values::boundary([&](const DisplayAttrsMgrListDesc& mode) { return read_mode(mode, borrowed(settings), rows, lights); }, borrowed(description));
}

extern "C" rhino_status rhino_display_mode_edit_apply(DisplayAttrsMgrListDesc* description, const rhino_mode_edit* edit) noexcept {
    return values::boundary(values::main_thread_only(edit_mode), borrowed(description), borrowed(edit));
}

// --- [TABLE]

extern "C" rhino_status rhino_display_mode_copy(rhino_uuid source, rhino_uuid id, bool persistent) noexcept {
    return values::boundary([=] {
        const auto uuid = std::bit_cast<ON_UUID>(id);
        return mode_of(source)
            .and_then([&](const DisplayAttrsMgrListDesc& basis) {
                return require(!ON_UuidIsNil(uuid), values::Rhino_error::invalid)
                    .and_then([&] { return require(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(uuid) == nullptr, values::Rhino_error::declined); })
                    .and_then([&] { return present(CRhinoDisplayAttrsMgr::CreateDuplicateAttrs(basis), values::Rhino_error::declined); });
            })
            .and_then([&](DisplayAttrsMgrListDesc& copy) {
                return values::display_attributes_of(copy).transform([&](CDisplayPipelineAttributes& attributes) {
                    attributes.SetUuid(uuid);
                    copy.m_bProfilePersistent = persistent;
                    copy.m_bAddToMenu = false;
                });
            });
    });
}

extern "C" rhino_status rhino_display_mode_concept_read(rhino_uuid* mode) noexcept {
    return values::boundary(borrowed(mode), [] static -> std::expected<rhino_uuid, values::Rhino_error> { return std::bit_cast<rhino_uuid>(CRhinoDisplayAttrsMgr::ArchitectureModeId()); });
}

extern "C" rhino_status rhino_display_mode_pipelines_read(rhino_rows pipelines) noexcept {
    return values::boundary(pipelines, values::main_thread_only([] static {
        DisplayAttrsMgrList modes;
        CRhinoDisplayAttrsMgr::GetDisplayAttrsList(modes);
        return traverse(modes, [](const DisplayAttrsMgrListDesc& mode) static {
            return values::display_attributes_of(mode).transform([](const CDisplayPipelineAttributes& attributes) static { return std::bit_cast<rhino_uuid>(attributes.PipelineId()); });
        });
    }));
}

// --- [PIPELINES]

namespace {

template <std::size_t Index>
auto create_pipeline() noexcept -> ON_Object* _Nullable {
    return values::contain(std::unique_ptr<Staged_pipeline>{}, [] static { return std::make_unique<Staged_pipeline>(Slot::factories[Index]); }).release();
}

auto identity_of(Slot& slot, const ON_UUID& id) -> const ON_ClassId& {
    const auto claim = [&] -> const ON_ClassId& {
        constexpr auto creators = []<std::size_t... Index>(std::index_sequence<Index...>) static { return std::array{&create_pipeline<Index>...}; }(std::make_index_sequence<Slot::factories.size()>{});
        const auto index = static_cast<std::size_t>(std::ranges::distance(Slot::factories.data(), &slot));
        ON_String text;
        const std::string name = std::format("{} {}", ON_CLASS_RTTI(CRhinoDisplayPipeline_OGL).ClassName(), ON_UuidToString(id, text));
        return slot.identity.emplace(name.c_str(), ON_CLASS_RTTI(CRhinoDisplayPipeline_OGL).ClassName(), creators[index], text.Array());
    };
    return slot.identity ? *slot.identity : claim();
}

}

auto reset_pipelines(std::optional<const CRhinoDoc&> spared) -> void {
    CRhinoDocIterator documents;
    documents.IncludeHeadlessDocuments(true);
    const auto reset = [spared](const CRhinoDoc& document) { return !document.IsClosing() && (!spared || &*spared != &document); };
    std::ranges::for_each(values::objects_in(documents) | std::views::filter(reset), &CRhinoDoc::ResetViewPipelines);
}

auto register_pipeline(Displays& displays, const rhino_pipeline& pipeline, rhino_pipeline_callbacks callbacks) -> std::expected<rhino_handle, values::Rhino_error> {
    const auto id = std::bit_cast<ON_UUID>(pipeline.id);
    const ON_ClassId* const existing = ON_ClassId::ClassId(id);
    const auto slot = std::ranges::find_if(Slot::factories, [existing](const Slot& held) { return held.identity ? &*held.identity == existing : existing == nullptr; });
    const auto vacant = [&] { return slot->gate.run([&] { return !slot->registered; }); };
    return build_from(
        [&](const ON_wString& name, rhino_pipeline_stage_flags replaced, rhino_pipeline_stage_flags observed) {
            return displays.pipelines.add([&] {
                const ON_ClassId& identity = identity_of(*slot, id);
                std::shared_ptr<Pipeline> held{new Pipeline{*slot, values::Registration{callbacks, displays.closing}, replaced, observed}, values::Release_on_main_thread<Pipeline>{}};
                slot->gate.run([&] { slot->registered = held; });
                return require(RegisterDisplayPipeline(&identity, id, name, pipeline.wireframe, pipeline.shaded), values::Rhino_error::declined).and_then([&] {
                    held->installed.emplace(identity);
                    reset_pipelines();
                    return values::Live_registration::adopt(std::move(held));
                });
            });
        },
        values::require_callbacks(callbacks)
            .and_then([&] { return require(!ON_UuidIsNil(id), values::Rhino_error::invalid); })
            .and_then([&] { return require(slot != Slot::factories.end(), existing == nullptr ? values::Rhino_error::out_of_memory : values::Rhino_error::declined); })
            .and_then([&] { return require(vacant(), values::Rhino_error::declined); })
            .and_then([&] { return values::terminated_text(pipeline.name); }),
        values::flag_set_of(pipeline.replaced),
        values::flag_set_of(pipeline.observed));
}

extern "C" rhino_status rhino_display_pipeline_find(rhino_uuid pipeline) noexcept {
    return values::boundary(values::main_thread_only([pipeline] {
        RegisteredPipeline found{};
        return require(FindRegisteredPipeline(std::bit_cast<ON_UUID>(pipeline), found), values::Rhino_error::missing);
    }));
}

extern "C" rhino_status rhino_display_pipelines_reset(uint32_t document) noexcept {
    return values::boundary([document] { return values::open_document(document).transform(&CRhinoDoc::ResetViewPipelines); });
}

}
