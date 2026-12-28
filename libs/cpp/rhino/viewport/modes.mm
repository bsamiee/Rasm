#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <flat_map>
#include <functional>
#include <memory>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <tuple>
#include <utility>
#include <vector>

#include "pipelines.h"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.hpp"
#include "rhino/values/text.hpp"
#include "rhino/values/threads.hpp"

namespace rhino::viewport {

namespace {

// --- [TYPES] ---------------------------------------------------------------------------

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
        const auto name = key_of(section == nullptr ? std::wstring_view{} : section, key == nullptr ? std::nullopt : std::optional{std::wstring_view{key}});
        return name.transform([&](const Key& held) { return rows_.insert_or_assign(held, ON_wString{value}); }).has_value();
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        const auto name = key_of(section == nullptr ? std::wstring_view{} : section, key == nullptr ? std::nullopt : std::optional{std::wstring_view{key}});
        const auto found = name ? rows_.find(*name) : rows_.end();
        const auto held = values::borrowed(found == rows_.end() ? nullptr : &found->second);
        std::ranges::for_each(held, [&value](const ON_wString& text) { value = text; });
        return held.has_value();
    }

    auto read(const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error> {
        values::Text_rows texts;
        return values::traverse(rows_, [&texts](const auto& row) {
            const auto& [name, value] = row;
            return values::build_from([](rhino_text section, rhino_text key, rhino_text text) static { return rhino_mode_row{.section = section, .key = key, .value = text}; },
                texts.try_view(name.section),
                texts.try_view(name.entry),
                texts.try_view(value));
        }).transform([&receiver](const auto& rows) { values::deliver(receiver, rows); });
    }

    auto write(std::span<const rhino_mode_row> rows) -> std::expected<std::optional<int>, values::Rhino_error> {
        bool lights_changed = false;
        return values::each(rows, [this, &lights_changed](const rhino_mode_row& row) {
            return values::build_from(
                [this, &lights_changed](const ON_wString& section, const ON_wString& key, ON_wString value) {
                    Key name{.section = std::wstring{values::view_of(section)}, .entry = std::wstring{values::view_of(key)}};
                    const auto replaces = [&] {
                        const auto previous = rows_.find(name);
                        return previous == rows_.end() || previous->second != value;
                    };
                    lights_changed = lights_changed || (lamp(name) && replaces());
                    rows_.insert_or_assign(std::move(name), std::move(value));
                },
                values::terminated_text(row.section),
                values::terminated_text(row.key),
                values::terminated_text(row.value));
        }).and_then([this, &lights_changed] -> std::expected<std::optional<int>, values::Rhino_error> {
            const auto count = [this] {
                return values::filled(0, values::Rhino_error::invalid, [this](int& answer) {
                    return LoadProfileInt((root_ + L"\\Lighting").c_str(), L"LightCount", &answer) && answer >= 0;
                }).transform([](int answer) static { return std::optional{answer}; });
            };
            return lights_changed ? count() : std::expected<std::optional<int>, values::Rhino_error>{};
        });
    }

private:
    static auto lamp(const Key& key) -> bool {
        constexpr std::wstring_view prefix = L"Light";
        const std::wstring_view entry = key.entry;
        return key.section == L"Lighting" && (entry == L"LightCount" || (entry.starts_with(prefix) && entry.size() > prefix.size() && entry[prefix.size()] >= L'0' && entry[prefix.size()] <= L'9'));
    }

    auto key_of(std::wstring_view path, std::optional<std::wstring_view> key) const -> std::optional<Key> {
        const auto offset = root_.size();
        return path.starts_with(root_) && (path.size() == offset || path[offset] == L'\\')
                   ? key.transform([&](std::wstring_view entry) { return Key{.section = std::wstring{path.substr(std::min(path.size(), offset + 1U))}, .entry = std::wstring{entry}}; })
                   : std::nullopt;
    }

    std::wstring root_;
    mutable std::flat_map<Key, ON_wString> rows_;
};

struct Runtime_appearance {
    explicit Runtime_appearance(const CDisplayPipelineAttributes& attributes)
        : iso_{attributes.IsoDrawEffectSettings()},
          ssao_radius_{attributes.GetSSAORadiusMultiplier()},
          dither_{attributes.GetDitherTransparencyEffectAmount()},
          custom_meshes_{attributes.SupportsCustomRenderMeshes()},
          post_gamma_{attributes.m_customLinearWorkflowSettings.PostProcessGammaOn()} {
        attributes.GetColorFadeEffect(fade_color_, fade_amount_);
        attributes.GetDiagonalHatchEffect(hatch_strength_, hatch_width_);
    }

    auto operator==(const Runtime_appearance& other) const -> bool {
        return custom_meshes_ == other.custom_meshes_ && post_gamma_ == other.post_gamma_ && fade_color_ == other.fade_color_ && std::strong_order(ssao_radius_, other.ssao_radius_) == 0
               && std::strong_order(fade_amount_, other.fade_amount_) == 0 && std::strong_order(dither_, other.dither_) == 0 && std::strong_order(hatch_strength_, other.hatch_strength_) == 0
               && std::strong_order(hatch_width_, other.hatch_width_) == 0 && (iso_ == other.iso_ || (iso_ && other.iso_ && *iso_ == *other.iso_));
    }

    auto apply(CDisplayPipelineAttributes& attributes) const -> void {
        auto settings = iso_;
        attributes.SetIsoDrawEffectSettings(settings);
        attributes.SetSSAORadiusMultiplier(ssao_radius_);
        attributes.SetSupportsCustomRenderMeshes(custom_meshes_);
        attributes.m_customLinearWorkflowSettings.SetPostProcessGammaOn(post_gamma_);
        attributes.SetColorFadeEffect(fade_color_, fade_amount_);
        attributes.SetDitherTransparencyEffect(dither_);
        attributes.SetDiagonalHatchEffect(hatch_strength_, hatch_width_);
    }

private:
    std::shared_ptr<const CRhinoIsoDrawEffect> iso_;
    double ssao_radius_;
    ON_Color fade_color_;
    float fade_amount_{};
    float dither_;
    float hatch_strength_{};
    float hatch_width_{};
    bool custom_meshes_;
    bool post_gamma_;
};

struct Mode_edit {
    bool due;
    void (*_Nonnull apply)(CDisplayPipelineAttributes& held, const CDisplayPipelineAttributes& stated);
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mode_of(const rhino_uuid& mode) -> std::expected<std::reference_wrapper<DisplayAttrsMgrListDesc>, values::Rhino_error> {
    return values::require_main_thread().and_then([&mode] { return values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(mode)), values::Rhino_error::missing); });
}

auto attributes_of(const DisplayAttrsMgrListDesc& mode) -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, values::Rhino_error> {
    return values::present(mode.m_pAttrs, values::Rhino_error::missing);
}

auto draft_attributes(const DisplayAttrsMgrListDesc& draft) -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, values::Rhino_error> {
    return values::require_main_thread().and_then([&draft] { return attributes_of(draft); });
}

auto built_in_defaults(DisplayAttrsMgrListDesc source) -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    return values::filled(DisplayAttrsMgrListDesc{}, values::Rhino_error::missing, [&](DisplayAttrsMgrListDesc& defaults) { return source.GetBuiltInDefaults(defaults); });
}

// --- [DRAFTS]

auto adopt_appearance(DisplayAttrsMgrListDesc& target, DisplayAttrsMgrListDesc& source) -> std::expected<void, values::Rhino_error> {
    return values::build_from(
        [&](const CDisplayPipelineAttributes& prior, CDisplayPipelineAttributes& appearance) {
            appearance.SetUuid(prior.Id());
            appearance.SetName(prior.Name());
            std::swap(target.m_pAttrs, source.m_pAttrs);
            target.m_bSupportsShadeCmd = source.m_bSupportsShadeCmd;
            target.m_bSupportsShading = source.m_bSupportsShading;
            target.m_bAllowObjectAssignment = source.m_bAllowObjectAssignment;
            target.m_bShadedPipelineRequired = source.m_bShadedPipelineRequired;
            target.m_bWireframePipelineRequired = source.m_bWireframePipelineRequired;
            target.m_bPipelineLocked = source.m_bPipelineLocked;
            target.m_bSupportsStereo = source.m_bSupportsStereo;
        },
        attributes_of(target),
        attributes_of(source));
}

auto equal_light(const ON_Light& current, const ON_Light& target) -> std::expected<bool, values::Rhino_error> {
    const auto version = ON_BinaryArchive::CurrentArchiveVersion();
    const auto opennurbs = ON_BinaryArchive::ArchiveOpenNURBSVersionToWrite(static_cast<unsigned int>(version), ON::Version());
    const auto write = [&](ON_Buffer& buffer, const ON_Light& light) {
        ON_BinaryArchiveBuffer archive{ON::archive_mode::write3dm, &buffer};
        return archive.SetArchive3dmVersion(version) && archive.SetOpenNURBS3dmVersion(opennurbs) && archive.WriteObject(light);
    };
    ON_Buffer left;
    ON_Buffer right;
    return values::require(write(left, current) && write(right, target), values::Rhino_error::failed).transform([&] {
        return current.m_bShadowIntensityFixed == target.m_bShadowIntensityFixed && ON_Buffer::Compare(left, right) == 0;
    });
}

auto equal_lights(const ON_ObjectArray<ON_Light>& current, const ON_ObjectArray<ON_Light>& target) -> std::expected<bool, values::Rhino_error> {
    return current.Count() == target.Count() ? std::ranges::fold_left(std::views::zip(current, target),
                                                   std::expected<bool, values::Rhino_error>{true},
                                                   [](auto equal, const auto& lights) static {
                                                       return equal.and_then([&](bool same) -> std::expected<bool, values::Rhino_error> {
                                                           return same ? equal_light(std::get<0>(lights), std::get<1>(lights)) : std::expected<bool, values::Rhino_error>{false};
                                                       });
                                                   })
                                             : std::expected<bool, values::Rhino_error>{false};
}

auto publish_mode(const DisplayAttrsMgrListDesc& live, const DisplayAttrsMgrListDesc& draft) -> std::expected<rhino_mode_publication, values::Rhino_error> {
    return values::build_from(
        [&](CDisplayPipelineAttributes& current, const CDisplayPipelineAttributes& target) {
            const auto publish_host = [&] {
                return values::require(CRhinoDisplayAttrsMgr::UpdateAttributes(draft), values::Rhino_error::declined).transform([] static { return rhino_mode_publication_host; });
            };
            const auto publish_payload = [&] {
                const bool runtime_changed = !(Runtime_appearance{current} == Runtime_appearance{target});
                const bool rendering_changed = current.DynamicRangeQuality() != target.DynamicRangeQuality() || current.SurfaceColorWriting() != target.SurfaceColorWriting();
                return equal_lights(current.m_Lights, target.m_Lights).transform([&](bool same_lights) {
                    const bool changed = !same_lights || runtime_changed || rendering_changed;
                    const std::array edits{
                        Mode_edit{
                            .due = !same_lights,
                            .apply = [](CDisplayPipelineAttributes& held, const CDisplayPipelineAttributes& stated) static { held.m_Lights = ON_ObjectArray<ON_Light>{stated.m_Lights}; }
                        },
                        Mode_edit{.due = runtime_changed, .apply = [](CDisplayPipelineAttributes& held, const CDisplayPipelineAttributes& stated) static { Runtime_appearance{stated}.apply(held); }},
                        Mode_edit{
                            .due = rendering_changed,
                            .apply =
                                [](CDisplayPipelineAttributes& held, const CDisplayPipelineAttributes& stated) static {
                                    held.SetDynamicRangeQuality(stated.DynamicRangeQuality());
                                    held.EnableSurfaceColorWriting(stated.SurfaceColorWriting());
                                }
                        },
                        Mode_edit{.due = changed, .apply = [](CDisplayPipelineAttributes&, const CDisplayPipelineAttributes&) static { CRhinoDisplayAttrsMgr::SetIsModified(true); }}
                    };
                    std::ranges::for_each(edits | std::views::filter(&Mode_edit::due), [&](const Mode_edit& edit) { std::invoke(edit.apply, current, target); });
                    return changed ? rhino_mode_publication_payload : rhino_mode_publication_unchanged;
                });
            };
            return live == draft ? publish_payload() : publish_host();
        },
        attributes_of(live),
        attributes_of(draft));
}

}

extern "C" rhino_status rhino_display_mode_draft_defaults(void* draft) noexcept {
    return values::boundary(
        [](DisplayAttrsMgrListDesc& description) static {
            return values::require_main_thread().and_then([&] { return built_in_defaults(description); }).and_then([&](DisplayAttrsMgrListDesc defaults) {
                return adopt_appearance(description, defaults);
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_draft_appearance(void* target, const void* source) noexcept {
    return values::boundary(
        [](DisplayAttrsMgrListDesc& receiving, const DisplayAttrsMgrListDesc& edited) static {
            return values::require_main_thread().and_then([&] {
                DisplayAttrsMgrListDesc copy{edited};
                return adopt_appearance(receiving, copy);
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(target)),
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(source)));
}

extern "C" rhino_status rhino_display_mode_draft_publish(const void* draft, rhino_mode_publication* publication) noexcept {
    return values::boundary(
        values::borrowed(publication),
        [](const DisplayAttrsMgrListDesc& held) static {
            return draft_attributes(held).and_then([&](const CDisplayPipelineAttributes& attributes) {
                return mode_of(std::bit_cast<rhino_uuid>(attributes.Id())).and_then([&](const DisplayAttrsMgrListDesc& live) { return publish_mode(live, held); });
            });
        },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)));
}

// --- [ROWS]

namespace {

auto read_rows(const DisplayAttrsMgrListDesc& mode, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return attributes_of(mode).and_then([&](const CDisplayPipelineAttributes& attributes) {
        Mode_profile profile{attributes.Id()};
        return values::require(mode.SaveProfile(CRhinoDisplayAttrsMgr::ProfileSection(), profile), values::Rhino_error::declined).and_then([&] { return profile.read(receiver); });
    });
}

auto overlay_rows(const DisplayAttrsMgrListDesc& mode, const rhino_uuid& id, std::span<const rhino_mode_row> rows, DisplayAttrsMgrListDesc defaults)
    -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    return values::build_from(
        [&](const CDisplayPipelineAttributes& attributes, CDisplayPipelineAttributes& basis) {
            const auto* const section = CRhinoDisplayAttrsMgr::ProfileSection();
            Mode_profile profile{attributes.Id()};
            basis.SetUuid(attributes.Id());
            return values::require(defaults.SaveProfile(section, profile), values::Rhino_error::declined).and_then([&] { return profile.write(rows); }).and_then([&](std::optional<int> lights) {
                auto preserved = std::move(basis.m_Lights);
                basis.m_Lights.Empty();
                const Runtime_appearance runtime{basis};
                return values::filled(mode, values::Rhino_error::mismatched, [&](DisplayAttrsMgrListDesc& held) {
                    held.LoadProfile(section, profile, defaults);
                    held.m_bProfilePersistent = mode.m_bProfilePersistent;
                    const auto complete = [&](CDisplayPipelineAttributes& loaded) {
                        const auto keep = [&] {
                            loaded.m_Lights = std::move(preserved);
                            return true;
                        };
                        const bool matched = lights ? loaded.m_Lights.Count() == *lights : keep();
                        runtime.apply(loaded);
                        return matched;
                    };
                    return held.m_pAttrs != nullptr && held.m_pAttrs->Id() == std::bit_cast<ON_UUID>(id) && complete(*held.m_pAttrs);
                });
            });
        },
        attributes_of(mode),
        attributes_of(defaults));
}

auto update_mode(const DisplayAttrsMgrListDesc& live, const rhino_uuid& id, std::span<const rhino_mode_row> rows, const DisplayAttrsMgrListDesc& defaults) -> std::expected<void, values::Rhino_error> {
    return overlay_rows(live, id, rows, defaults).and_then([&live](const DisplayAttrsMgrListDesc& draft) { return publish_mode(live, draft); }).transform([](rhino_mode_publication) static {});
}

}

extern "C" rhino_status rhino_display_mode_rows_read(rhino_uuid mode, bool factory, rhino_rows rows) noexcept {
    return values::boundary(
        [&mode, factory](const rhino_rows& receiver) {
            return mode_of(mode).and_then([&](const DisplayAttrsMgrListDesc& live) {
                return factory ? built_in_defaults(live).and_then([&](const DisplayAttrsMgrListDesc& defaults) { return read_rows(defaults, receiver); }) : read_rows(live, receiver);
            });
        },
        values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_rows_write(rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const DisplayAttrsMgrListDesc& live, std::span<const rhino_mode_row> entries) { return update_mode(live, mode, entries, live); }, mode_of(mode), values::elements_of(rows, count));
    });
}

extern "C" rhino_status rhino_display_mode_rows_rebase(rhino_uuid mode, rhino_uuid basis, bool prefer_factory, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const DisplayAttrsMgrListDesc& live, const DisplayAttrsMgrListDesc& source, std::span<const rhino_mode_row> entries) {
                return update_mode(live, mode, entries, prefer_factory ? built_in_defaults(source).value_or(source) : source);
            },
            mode_of(mode),
            mode_of(basis),
            values::elements_of(rows, count));
    });
}

extern "C" rhino_status rhino_display_mode_draft_rows_read(const void* draft, rhino_rows rows) noexcept {
    return values::boundary([](const DisplayAttrsMgrListDesc& held, const rhino_rows& receiver) { return values::require_main_thread().and_then([&] { return read_rows(held, receiver); }); },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)),
        values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_draft_rows_write(void* draft, rhino_uuid mode, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& held) {
            return values::require_main_thread()
                .and_then([&] { return values::elements_of(rows, count); })
                .and_then([&](std::span<const rhino_mode_row> entries) { return overlay_rows(held, mode, entries, held); })
                .transform([&held](const DisplayAttrsMgrListDesc& overlaid) { held = overlaid; });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

// --- [LIGHTS]

namespace {

auto replace_lights(CDisplayPipelineAttributes& attributes, std::span<const void* const> entries) -> std::expected<void, values::Rhino_error> {
    ON_ObjectArray<ON_Light> lights;
    const auto append = [&](const void* entry) {
        return values::as<ON_Light>(entry).and_then([&](const ON_Light& light) {
            return values::require(light.IsValid(), values::Rhino_error::invalid).transform([&] {
                const auto* const prior = attributes.m_Lights.At(lights.Count());
                auto& copy = lights.AppendNew();
                copy = light;
                const auto assigned = [prior] { return prior != nullptr && !ON_UuidIsNil(prior->m_light_id) ? prior->m_light_id : ON_CreateId(); };
                copy.m_light_id = ON_UuidIsNil(light.m_light_id) ? assigned() : light.m_light_id;
            });
        });
    };
    return values::require(entries.empty() || lights.Reserve(entries.size()) != nullptr, values::Rhino_error::out_of_memory).and_then([&] { return values::each(entries, append); }).transform([&] {
        attributes.m_Lights = std::move(lights);
    });
}

}

extern "C" rhino_status rhino_display_mode_draft_lights_read(const void* draft, rhino_owned_rows rows) noexcept {
    return values::boundary(
        [](const DisplayAttrsMgrListDesc& mode, const rhino_owned_rows& receiver) static {
            return draft_attributes(mode).and_then([&receiver](const CDisplayPipelineAttributes& attributes) {
                const auto& lights = attributes.m_Lights;
                const auto identities = lights | std::views::transform([](const ON_Light& light) static { return std::bit_cast<rhino_uuid>(light.m_light_id); }) | std::ranges::to<std::vector>();
                auto copies = lights | std::views::transform([](const ON_Light& light) static { return std::make_unique<ON_Light>(light); }) | std::ranges::to<std::vector>();
                return values::deliver_owned(receiver, identities, std::span{copies});
            });
        },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)),
        values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_draft_light_geometry_write(void* draft, const void* const* lights, size_t count) noexcept {
    return values::boundary(
        [lights, count](DisplayAttrsMgrListDesc& mode) {
            return values::build_from(
                replace_lights, draft_attributes(mode), values::require(std::in_range<int>(count), values::Rhino_error::out_of_range).and_then([=] { return values::elements_of(lights, count); }));
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

// --- [RENDERING]

namespace {

auto rendering_of(const CDisplayPipelineAttributes& attributes) -> rhino_mode_rendering {
    return {
        .ssao_radius_multiplier = attributes.GetSSAORadiusMultiplier(),
        .dynamic_range = static_cast<rhino_mode_dynamic_range>(attributes.DynamicRangeQuality()),
        .custom_render_meshes = attributes.SupportsCustomRenderMeshes(),
        .post_gamma = attributes.m_customLinearWorkflowSettings.PostProcessGammaOn(),
        .surface_color = attributes.SurfaceColorWriting(),
        .reserved = 0U
    };
}

auto apply_rendering(CDisplayPipelineAttributes& attributes, const rhino_mode_rendering& rendering) -> void {
    attributes.SetSSAORadiusMultiplier(rendering.ssao_radius_multiplier);
    attributes.SetDynamicRangeQuality(std::to_underlying(rendering.dynamic_range));
    attributes.SetSupportsCustomRenderMeshes(rendering.custom_render_meshes);
    attributes.m_customLinearWorkflowSettings.SetPostProcessGammaOn(rendering.post_gamma);
    attributes.EnableSurfaceColorWriting(rendering.surface_color);
}

}

extern "C" rhino_status rhino_display_mode_draft_rendering_read(const void* draft, rhino_mode_rendering* rendering) noexcept {
    return values::boundary(
        values::borrowed(rendering),
        [](const DisplayAttrsMgrListDesc& mode) static { return draft_attributes(mode).transform(rendering_of); },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_draft_rendering_write(void* draft, rhino_mode_rendering rendering) noexcept {
    return values::boundary(
        [&rendering](DisplayAttrsMgrListDesc& mode) {
            return values::build_from([&rendering](CDisplayPipelineAttributes& attributes, rhino_mode_dynamic_range, double) { apply_rendering(attributes, rendering); },
                draft_attributes(mode),
                values::enumerator_of(rendering.dynamic_range),
                values::valid(rendering.ssao_radius_multiplier));
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

// --- [ISO_BANDS]

namespace {

auto iso_of(const CRhinoIsoDrawEffect& effect, const rhino_rows& receiver) -> rhino_mode_iso {
    const auto colors = std::views::indices(static_cast<int>(rhino_mode_iso_capacity_bands))
                        | std::views::transform([&effect](int band) { return rhino_color{.argb = values::argb_of(effect.GetBandColor(band))}; })
                        | std::ranges::to<std::vector>();
    values::deliver(receiver, colors);
    return {
        .point = std::bit_cast<rhino_point>(effect.GetPoint()),
        .direction = std::bit_cast<rhino_vector>(effect.GetDirection()),
        .gap_size = effect.GapSize(),
        .falloff = effect.Falloff(),
        .rotation_radians = effect.RotationRadians(),
        .gap_color = {.argb = values::argb_of(effect.GapColor())},
        .mode = static_cast<std::int32_t>(effect.DrawMode()),
        .frequency = effect.Frequency(),
        .used_band_count = effect.UsedBandCount(),
        .discard_gap = effect.DiscardGap(),
        .reserved = {}
    };
}

auto replace_iso(CDisplayPipelineAttributes& attributes, const rhino_mode_iso& iso, std::span<const rhino_color> bands) -> std::expected<void, values::Rhino_error> {
    const auto set = [&](IsoDrawMode mode) {
        const auto prior = attributes.IsoDrawEffectSettings();
        auto effect = prior ? std::make_shared<CRhinoIsoDrawEffect>(*prior) : std::make_shared<CRhinoIsoDrawEffect>();
        effect->SetDrawMode(mode);
        effect->SetFrequency(iso.frequency);
        effect->SetPoint(std::bit_cast<ON_3dPoint>(iso.point));
        effect->SetDirection(std::bit_cast<ON_3dVector>(iso.direction));
        effect->SetGapColor(values::color_of(iso.gap_color));
        effect->SetGapSize(iso.gap_size);
        effect->SetFalloff(iso.falloff);
        effect->SetRotation(iso.rotation_radians);
        effect->SetDiscardGap(iso.discard_gap);
        const auto placed = values::each(std::views::enumerate(bands), [&](const auto& band) {
            const auto& [index, color] = band;
            return values::require(effect->SetBandColor(static_cast<int>(index), values::color_of(color)), values::Rhino_error::declined);
        });
        return placed
            .and_then([&] {
                effect->SetUsedBandCount(iso.used_band_count);
                return values::require(effect->UsedBandCount() == iso.used_band_count, values::Rhino_error::declined);
            })
            .transform([&] {
                std::shared_ptr<const CRhinoIsoDrawEffect> owned{std::move(effect)};
                attributes.SetIsoDrawEffectSettings(owned);
            });
    };
    return values::require(std::in_range<std::uint8_t>(iso.mode) && bands.size() <= static_cast<std::size_t>(rhino_mode_iso_capacity_bands) && iso.used_band_count >= 0
                               && iso.used_band_count <= rhino_mode_iso_capacity_bands,
        values::Rhino_error::out_of_range)
        .and_then([&] { return values::enumerator_of(static_cast<IsoDrawMode>(iso.mode)); })
        .and_then(set);
}

}

extern "C" rhino_status rhino_display_mode_draft_iso_read(const void* draft, rhino_mode_iso* iso, rhino_rows bands) noexcept {
    return values::boundary(
        values::borrowed(iso),
        [](const DisplayAttrsMgrListDesc& mode, const rhino_rows& receiver) static {
            return draft_attributes(mode).and_then([&receiver](const CDisplayPipelineAttributes& attributes) {
                const auto effect = attributes.IsoDrawEffectSettings();
                return values::present(effect.get(), values::Rhino_error::missing).transform([&](const CRhinoIsoDrawEffect& held) { return iso_of(held, receiver); });
            });
        },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(draft)),
        values::receiver_of(bands));
}

extern "C" rhino_status rhino_display_mode_draft_iso_write(void* draft, const rhino_mode_iso* iso, const rhino_color* bands, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& mode) {
            return draft_attributes(mode).and_then([&](CDisplayPipelineAttributes& attributes) {
                const auto appearance = values::borrowed(iso);
                const auto applied = [&](const rhino_mode_iso& held) {
                    return values::elements_of(bands, count).and_then([&](std::span<const rhino_color> colors) { return replace_iso(attributes, held, colors); });
                };
                return appearance ? applied(*appearance) : values::all().transform([&attributes] { attributes.SetIsoDrawEffectSettings(nullptr); });
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

// --- [MODES]

namespace {

auto pipeline_of(const DisplayAttrsMgrListDesc& mode) -> std::expected<rhino_uuid, values::Rhino_error> {
    return attributes_of(mode).transform([](const CDisplayPipelineAttributes& attributes) static { return std::bit_cast<rhino_uuid>(attributes.PipelineId()); });
}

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
                return attributes_of(copy).transform([&](CDisplayPipelineAttributes& attributes) {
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
    return values::boundary(values::borrowed(pipeline), [mode] { return mode_of(mode).and_then(pipeline_of); });
}

extern "C" rhino_status rhino_display_mode_pipelines_read(rhino_rows rows) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver) static {
            return values::require_main_thread().and_then([&] {
                DisplayAttrsMgrList modes;
                CRhinoDisplayAttrsMgr::GetDisplayAttrsList(modes);
                return values::traverse(modes, pipeline_of).transform([&receiver](const auto& pipelines) { values::deliver(receiver, pipelines); });
            });
        },
        values::receiver_of(rows));
}

}
