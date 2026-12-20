#include <algorithm>
#include <bit>
#include <compare>
#include <cstddef>
#include <expected>
#include <flat_map>
#include <functional>
#include <optional>
#include <span>
#include <string>
#include <string_view>
#include <utility>

#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.h"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/viewport/pipelines.h"

namespace rhino::viewport {

namespace {

// --- [SERVICES] ------------------------------------------------------------------------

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
        const auto name = key_of(section, key);
        return name.transform([&](const Key& held) { return rows_.insert_or_assign(held, ON_wString{value}); }).has_value();
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        const auto name = key_of(section, key);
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

    auto write(std::span<const rhino_mode_row> rows) -> std::expected<int, values::Rhino_error> {
        return values::each(rows, [this](const rhino_mode_row& row) {
            return values::build_from(
                [this](const ON_wString& section, const ON_wString& key, ON_wString value) {
                    rows_.insert_or_assign(Key{.section = std::wstring{values::view_of(section)}, .entry = std::wstring{values::view_of(key)}}, std::move(value));
                },
                values::terminated_text(row.section),
                values::terminated_text(row.key),
                values::terminated_text(row.value));
        }).and_then([this] {
            return values::filled(0, values::Rhino_error::invalid, [this](int& count) { return LoadProfileInt((root_ + L"\\Lighting").c_str(), L"LightCount", &count) && count >= 0; });
        });
    }

private:
    auto key_of(const wchar_t* section, const wchar_t* key) const -> std::optional<Key> {
        const std::wstring_view path = section == nullptr ? std::wstring_view{} : section;
        const auto offset = root_.size();
        const bool held = key != nullptr && path.starts_with(root_) && (path.size() == offset || path[offset] == L'\\');
        return held ? std::optional{Key{.section = std::wstring{path.substr(std::min(path.size(), offset + 1U))}, .entry = std::wstring{key}}} : std::nullopt;
    }

    std::wstring root_;
    mutable std::flat_map<Key, ON_wString> rows_;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto mode_of(const rhino_uuid& mode) -> std::expected<std::reference_wrapper<DisplayAttrsMgrListDesc>, values::Rhino_error> {
    return values::require_main_thread().and_then([&mode] { return values::present(CRhinoDisplayAttrsMgr::FindDisplayAttrsDesc(std::bit_cast<ON_UUID>(mode)), values::Rhino_error::missing); });
}

auto attributes_of(const DisplayAttrsMgrListDesc& mode) -> std::expected<std::reference_wrapper<CDisplayPipelineAttributes>, values::Rhino_error> {
    return values::present(mode.m_pAttrs, values::Rhino_error::missing);
}

auto pipeline_of(const DisplayAttrsMgrListDesc& mode) -> std::expected<rhino_uuid, values::Rhino_error> {
    return attributes_of(mode).transform([](const CDisplayPipelineAttributes& attributes) static { return std::bit_cast<rhino_uuid>(attributes.PipelineId()); });
}

auto built_in_defaults(DisplayAttrsMgrListDesc source) -> std::expected<DisplayAttrsMgrListDesc, values::Rhino_error> {
    return values::filled(DisplayAttrsMgrListDesc{}, values::Rhino_error::missing, [&](DisplayAttrsMgrListDesc& defaults) { return source.GetBuiltInDefaults(defaults); });
}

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
            return values::require(defaults.SaveProfile(section, profile), values::Rhino_error::declined).and_then([&] { return profile.write(rows); }).and_then([&](int lights) {
                basis.m_Lights.Empty();
                return values::filled(mode, values::Rhino_error::mismatched, [&](DisplayAttrsMgrListDesc& held) {
                    held.LoadProfile(section, profile, defaults);
                    held.m_bProfilePersistent = mode.m_bProfilePersistent;
                    return held.m_pAttrs != nullptr && held.m_pAttrs->Id() == std::bit_cast<ON_UUID>(id) && held.m_pAttrs->m_Lights.Count() == lights;
                });
            });
        },
        attributes_of(mode),
        attributes_of(defaults));
}

auto update_mode(const DisplayAttrsMgrListDesc& live, const rhino_uuid& id, std::span<const rhino_mode_row> rows, const DisplayAttrsMgrListDesc& defaults) -> std::expected<void, values::Rhino_error> {
    return overlay_rows(live, id, rows, defaults).and_then([&live](const DisplayAttrsMgrListDesc& held) {
        return values::require(held == live || CRhinoDisplayAttrsMgr::UpdateAttributes(held), values::Rhino_error::declined);
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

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

extern "C" rhino_status rhino_display_mode_rows_rebase(rhino_uuid mode, rhino_uuid basis, bool factory, const rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary([=] {
        return values::build_from(
            [&](const DisplayAttrsMgrListDesc& live, const DisplayAttrsMgrListDesc& source, std::span<const rhino_mode_row> entries) {
                return update_mode(live, mode, entries, factory ? built_in_defaults(source).value_or(source) : source);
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

extern "C" rhino_status rhino_display_mode_draft_defaults(void* draft) noexcept {
    return values::boundary(
        [](DisplayAttrsMgrListDesc& description) static {
            return values::require_main_thread().and_then([&] { return built_in_defaults(description); }).and_then([&](DisplayAttrsMgrListDesc defaults) {
                return values::build_from(
                    [&](CDisplayPipelineAttributes& attributes, const CDisplayPipelineAttributes& prior) {
                        attributes.SetUuid(prior.Id());
                        defaults.m_bProfilePersistent = description.m_bProfilePersistent;
                        description = defaults;
                    },
                    attributes_of(defaults),
                    attributes_of(description));
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
}

extern "C" rhino_status rhino_display_mode_draft_lights(void* draft, const rhino_mode_light* lights, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& description) {
            return values::build_from(
                [](CDisplayPipelineAttributes& attributes, std::span<const rhino_mode_light> entries) static {
                    ON_ObjectArray<ON_Light> custom;
                    const auto append = [&](const rhino_mode_light& entry) {
                        auto direction = std::bit_cast<ON_3dVector>(entry.direction);
                        return values::require(direction.IsValid() && direction.Unitize(), values::Rhino_error::invalid).transform([&] {
                            const auto* const prior = attributes.m_Lights.At(custom.Count());
                            auto& light = custom.AppendNew();
                            light.m_light_id = prior != nullptr && !ON_UuidIsNil(prior->m_light_id) ? prior->m_light_id : ON_CreateId();
                            light.SetStyle(ON::camera_directional_light);
                            light.SetDirection(direction);
                            light.SetDiffuse(values::color_of(entry.diffuse));
                            light.SetSpecular(values::color_of(entry.specular));
                        });
                    };
                    return values::require(custom.Reserve(entries.size()) != nullptr, values::Rhino_error::out_of_memory).and_then([&] { return values::each(entries, append); }).transform([&] {
                        attributes.m_Lights = std::move(custom);
                        attributes.m_bUseLightColor = true;
                        attributes.m_eLightingScheme = LS_CUSTOM_LIGHTING;
                    });
                },
                values::require_main_thread().and_then([&] { return attributes_of(description); }),
                values::require(count > 0UZ && std::in_range<int>(count), values::Rhino_error::out_of_range).and_then([=] { return values::elements_of(lights, count); }));
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(draft)));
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
