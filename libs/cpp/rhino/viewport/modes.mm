#include "modes.h"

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

#include "data/outcomes/borrowed.hpp"
#include "data/outcomes/traversal.hpp"
#include "displays.hpp"
#include "rhino/arguments.hpp"
#include "rhino/boundary.hpp"
#include "rhino/buffers.h"
#include "rhino/enumerations.hpp"
#include "rhino/errors.h"
#include "rhino/errors.hpp"
#include "rhino/geometry.h"
#include "rhino/geometry.hpp"
#include "rhino/identities.h"
#include "rhino/pixels.hpp"
#include "rhino/text.hpp"
#include "rhino/threads.hpp"

using data::outcomes::borrowed;
using data::outcomes::each;
using data::outcomes::traverse;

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
        const auto held = borrowed(found == rows_.end() ? nullptr : &found->second);
        std::ranges::for_each(held, [&value](const ON_wString& text) { value = text; });
        return held.has_value();
    }

    auto hold(const DisplayAttrsMgrListDesc& mode, const CDisplayPipelineAttributes& attributes) -> std::expected<void, values::Rhino_error> {
        return values::require(mode.SaveProfile(CRhinoDisplayAttrsMgr::ProfileSection(), *this), values::Rhino_error::declined).transform([&] {
            rows_.insert_or_assign(Key{.section = {}, .entry = L"Name"}, ON_wString{attributes.EnglishName()});
        });
    }

    auto read(const rhino_rows& receiver) const -> std::expected<void, values::Rhino_error> {
        values::Text_rows texts;
        return traverse(rows_, [&texts](const auto& row) {
            const auto& [name, value] = row;
            return values::build_from([](rhino_text section, rhino_text key, rhino_text text) static { return rhino_mode_row{.section = section, .key = key, .value = text}; },
                texts.try_view(name.section),
                texts.try_view(name.entry),
                texts.try_view(value));
        }).transform([&receiver](const auto& rows) { values::deliver(receiver, rows); });
    }

    auto write(std::span<const rhino_mode_row> rows) -> std::expected<std::optional<int>, values::Rhino_error> {
        bool lights_changed = false;
        return each(rows, [this, &lights_changed](const rhino_mode_row& row) {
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

auto description_attributes(const DisplayAttrsMgrListDesc& description) -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, values::Rhino_error> {
    return values::require_main_thread().and_then([&description] { return attributes_of(description); });
}

auto built_in_defaults(DisplayAttrsMgrListDesc source) -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    return values::filled(DisplayAttrsMgrListDesc{}, values::Rhino_error::missing, [&](DisplayAttrsMgrListDesc& defaults) { return source.GetBuiltInDefaults(defaults); });
}

// --- [APPEARANCE]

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

auto publish_mode(const DisplayAttrsMgrListDesc& live, const DisplayAttrsMgrListDesc& description) -> std::expected<rhino_mode_publication, values::Rhino_error> {
    return values::build_from(
        [&](CDisplayPipelineAttributes& current, const CDisplayPipelineAttributes& target) {
            const auto publish_host = [&] {
                return values::require(CRhinoDisplayAttrsMgr::UpdateAttributes(description), values::Rhino_error::declined).transform([] static { return rhino_mode_publication_host; });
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
            return live == description ? publish_payload() : publish_host();
        },
        attributes_of(live),
        attributes_of(description));
}

auto publish(const DisplayAttrsMgrListDesc& description, const ON_UUID& id) -> std::expected<rhino_mode_publication, values::Rhino_error> {
    const auto live = [mode = std::bit_cast<rhino_uuid>(id)] { return mode_of(mode); };
    const auto pipeline = [&live] { return live().and_then(attributes_of).transform(&CDisplayPipelineAttributes::PipelineId); };
    return pipeline().and_then([&](const ON_UUID& prior) {
        return live().and_then([&description](const DisplayAttrsMgrListDesc& mode) { return publish_mode(mode, description); }).and_then([&](rhino_mode_publication publication) {
            return pipeline().transform([&](const ON_UUID& next) {
                const bool updated = publication == rhino_mode_publication_host && next == prior;
                const auto spared = borrowed<const CRhinoDoc>(updated ? RhinoApp().ActiveDoc() : nullptr);
                std::ranges::for_each(borrowed(publication == rhino_mode_publication_unchanged ? nullptr : &spared), reset_pipelines);
                return publication;
            });
        });
    });
}

}

extern "C" rhino_status rhino_display_mode_appearance_set(void* description, const void* source) noexcept {
    return values::boundary(
        [stated = borrowed(static_cast<const DisplayAttrsMgrListDesc*>(source))](DisplayAttrsMgrListDesc& held) {
            return values::require_main_thread()
                .and_then([&] { return stated ? std::expected<DisplayAttrsMgrListDesc, values::Rhino_error>{*stated} : built_in_defaults(held); })
                .and_then([&](DisplayAttrsMgrListDesc adopted) { return adopt_appearance(held, adopted); });
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rhino_status rhino_display_mode_publish(const void* description, rhino_mode_publication* publication) noexcept {
    return values::boundary(
        borrowed(publication),
        [](const DisplayAttrsMgrListDesc& held) static {
            return description_attributes(held).and_then([&held](const CDisplayPipelineAttributes& attributes) { return publish(held, attributes.Id()); });
        },
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

// --- [ROWS]

namespace {

auto read_rows(const DisplayAttrsMgrListDesc& mode, const rhino_rows& receiver) -> std::expected<void, values::Rhino_error> {
    return attributes_of(mode).and_then([&](const CDisplayPipelineAttributes& attributes) {
        Mode_profile profile{attributes.Id()};
        return profile.hold(mode, attributes).and_then([&] { return profile.read(receiver); });
    });
}

auto overlay_rows(const DisplayAttrsMgrListDesc& mode, std::span<const rhino_mode_row> rows) -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    DisplayAttrsMgrListDesc defaults{mode};
    return attributes_of(defaults).and_then([&](CDisplayPipelineAttributes& basis) {
        Mode_profile profile{basis.Id()};
        return profile.hold(defaults, basis).and_then([&] { return profile.write(rows); }).and_then([&](std::optional<int> lights) {
            auto preserved = std::move(basis.m_Lights);
            basis.m_Lights.Empty();
            const Runtime_appearance runtime{basis};
            return values::filled(mode, values::Rhino_error::mismatched, [&](DisplayAttrsMgrListDesc& held) {
                held.LoadProfile(CRhinoDisplayAttrsMgr::ProfileSection(), profile, defaults);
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
                return held.m_pAttrs != nullptr && held.m_pAttrs->Id() == basis.Id() && complete(*held.m_pAttrs);
            });
        });
    });
}

}

extern "C" rhino_status rhino_display_mode_rows_read(const void* description, rhino_rows rows) noexcept {
    return values::boundary([](const DisplayAttrsMgrListDesc& held, const rhino_rows& receiver) static { return values::require_main_thread().and_then([&] { return read_rows(held, receiver); }); },
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)),
        values::receiver_of(rows));
}

extern "C" rhino_status rhino_display_mode_rows_write(void* description, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& held) {
            return values::require_main_thread()
                .and_then([&] { return values::elements_of(rows, count); })
                .and_then([&](std::span<const rhino_mode_row> entries) { return overlay_rows(held, entries); })
                .transform([&held](const DisplayAttrsMgrListDesc& overlaid) { held = overlaid; });
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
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
    return values::require(entries.empty() || lights.Reserve(entries.size()) != nullptr, values::Rhino_error::out_of_memory).and_then([&] { return each(entries, append); }).transform([&] {
        attributes.m_Lights = std::move(lights);
    });
}

}

extern "C" rhino_status rhino_display_mode_lights_read(const void* description, rhino_rows lights) noexcept {
    return values::boundary(
        [](const DisplayAttrsMgrListDesc& mode, const rhino_rows& receiver) static {
            return description_attributes(mode).and_then([&receiver](const CDisplayPipelineAttributes& attributes) {
                const auto& held = attributes.m_Lights;
                const auto identities = held | std::views::transform([](const ON_Light& light) static { return std::bit_cast<rhino_uuid>(light.m_light_id); }) | std::ranges::to<std::vector>();
                auto copies = held | std::views::transform([](const ON_Light& light) static { return std::make_unique<ON_Light>(light); }) | std::ranges::to<std::vector>();
                return values::deliver(receiver, identities, std::span{copies});
            });
        },
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)),
        values::receiver_of(lights));
}

extern "C" rhino_status rhino_display_mode_lights_write(void* description, const void* const* lights, size_t count) noexcept {
    return values::boundary(
        [lights, count](DisplayAttrsMgrListDesc& mode) {
            return values::build_from(replace_lights, description_attributes(mode), values::require(std::in_range<int>(count), values::Rhino_error::out_of_range).and_then([=] {
                return values::elements_of(lights, count);
            }));
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

// --- [SETTINGS]

namespace {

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
    const auto effect = attributes.IsoDrawEffectSettings();
    return {
        .ssao_radius_multiplier = attributes.GetSSAORadiusMultiplier(),
        .iso = borrowed(effect.get()).transform(iso_of).value_or(rhino_mode_iso{}),
        .has_iso = effect != nullptr,
        .custom_render_meshes = attributes.SupportsCustomRenderMeshes(),
        .post_gamma = attributes.m_customLinearWorkflowSettings.PostProcessGammaOn(),
        .reserved = {}
    };
}

auto effect_of(const rhino_mode_iso& iso, const std::shared_ptr<const CRhinoIsoDrawEffect>& prior) -> std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error> {
    const auto set = [&](IsoDrawMode mode) -> std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error> {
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
        const auto placed = each(
            std::views::indices(iso.used_band_count), [&](std::int32_t band) { return values::require(effect->SetBandColor(band, values::color_of(iso.bands[band])), values::Rhino_error::declined); });
        return placed
            .and_then([&] {
                effect->SetUsedBandCount(iso.used_band_count);
                return values::require(effect->UsedBandCount() == iso.used_band_count, values::Rhino_error::declined);
            })
            .transform([&] { return std::shared_ptr<const CRhinoIsoDrawEffect>{std::move(effect)}; });
    };
    return values::require(std::in_range<std::uint8_t>(iso.mode) && iso.used_band_count >= 0 && std::cmp_less_equal(iso.used_band_count, std::size(iso.bands)), values::Rhino_error::out_of_range)
        .and_then([&] { return values::enumerator_of(static_cast<IsoDrawMode>(iso.mode)); })
        .and_then(set);
}

auto apply_settings(CDisplayPipelineAttributes& attributes, const rhino_mode_settings& settings) -> std::expected<void, values::Rhino_error> {
    const auto effect = settings.has_iso ? effect_of(settings.iso, attributes.IsoDrawEffectSettings()) : std::expected<std::shared_ptr<const CRhinoIsoDrawEffect>, values::Rhino_error>{};
    return values::build_from(
        [&](std::shared_ptr<const CRhinoIsoDrawEffect> iso, double ambient) {
            attributes.SetIsoDrawEffectSettings(iso);
            attributes.SetSSAORadiusMultiplier(ambient);
            attributes.SetSupportsCustomRenderMeshes(settings.custom_render_meshes);
            attributes.m_customLinearWorkflowSettings.SetPostProcessGammaOn(settings.post_gamma);
        },
        effect,
        values::valid(settings.ssao_radius_multiplier));
}

}

extern "C" rhino_status rhino_display_mode_settings_read(const void* description, rhino_mode_settings* settings) noexcept {
    return values::boundary(
        borrowed(settings),
        [](const DisplayAttrsMgrListDesc& mode) static { return description_attributes(mode).transform(settings_of); },
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rhino_status rhino_display_mode_settings_write(void* description, const rhino_mode_settings* settings) noexcept {
    return values::boundary(
        [](DisplayAttrsMgrListDesc& mode, const rhino_mode_settings& stated) static {
            return description_attributes(mode).and_then([&stated](CDisplayPipelineAttributes& attributes) { return apply_settings(attributes, stated); });
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)),
        borrowed(settings));
}

// --- [TABLE]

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
    return values::boundary(borrowed(mode), [] static -> std::expected<rhino_uuid, values::Rhino_error> { return std::bit_cast<rhino_uuid>(CRhinoDisplayAttrsMgr::ArchitectureModeId()); });
}

extern "C" rhino_status rhino_display_mode_pipelines_read(rhino_rows pipelines) noexcept {
    return values::boundary(
        [](const rhino_rows& receiver) static {
            return values::require_main_thread().and_then([&] {
                DisplayAttrsMgrList modes;
                CRhinoDisplayAttrsMgr::GetDisplayAttrsList(modes);
                const auto identity = [](const DisplayAttrsMgrListDesc& mode) static {
                    return attributes_of(mode).transform([](const CDisplayPipelineAttributes& attributes) static { return std::bit_cast<rhino_uuid>(attributes.PipelineId()); });
                };
                return traverse(modes, identity).transform([&receiver](const auto& found) { values::deliver(receiver, found); });
            });
        },
        values::receiver_of(pipelines));
}

}
