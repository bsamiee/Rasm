#include "rhino/viewport/pipelines/modes.h"

#include <algorithm>
#include <bit>
#include <compare>
#include <concepts>
#include <cstddef>
#include <expected>
#include <flat_map>
#include <functional>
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

namespace rhino::viewport {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto* section_root = L"DisplayMode";

// --- [MODELS] --------------------------------------------------------------------------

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
            return rasm_rhino_mode_row{
                .section = texts.view(key.section), .key = texts.view(key.name), .value = texts.view(std::wstring_view{static_cast<const wchar_t*>(value), static_cast<std::size_t>(value.Length())})
            };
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

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_display_mode_rows_read(const void* description, bool factory, rasm_rhino_rows rows) noexcept {
    return values::boundary(
        [=](const auto&, const DisplayAttrsMgrListDesc& source) {
            DisplayAttrsMgrListDesc mode{source};
            return values::require(!factory || mode.GetBuiltInDefaults(mode), values::Rhino_error::missing)
                .and_then([&] { return values::present(mode.m_pAttrs, values::Rhino_error::missing); })
                .and_then([&](const CDisplayPipelineAttributes& attrs) {
                    Mode_profile profile{attrs.Id()};
                    return values::require(mode.SaveProfile(section_root, profile), values::Rhino_error::declined).transform([&] {
                        profile.read([&](std::span<const rasm_rhino_mode_row> held) { values::deliver(rows, held); });
                    });
                });
        },
        values::borrowed(rows.receive),
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_rows_write(void* description, const rasm_rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& mode) {
            return values::present(mode.m_pAttrs, values::Rhino_error::missing).and_then([&](const CDisplayPipelineAttributes& attrs) {
                return values::elements_of(rows, count)
                    .and_then([](std::span<const rasm_rhino_mode_row> taken) static { return values::traverse(taken, row_of); })
                    .transform([&](std::vector<Profile_row> decoded) {
                        const DisplayAttrsMgrListDesc defaults{mode};
                        Mode_profile profile{attrs.Id(), std::move(decoded)};
                        mode.LoadProfile(section_root, profile, defaults);
                    });
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_identity_set(void* description, rasm_rhino_uuid id, bool persistent) noexcept {
    return values::boundary(
        [=](DisplayAttrsMgrListDesc& mode) {
            return values::present(mode.m_pAttrs, values::Rhino_error::missing).transform([&](CDisplayPipelineAttributes& attributes) {
                attributes.SetUuid(std::bit_cast<ON_UUID>(id));
                mode.m_bProfilePersistent = persistent;
            });
        },
        values::borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_display_mode_pipeline_read(const void* description, rasm_rhino_uuid* pipeline) noexcept {
    return values::boundary(
        values::borrowed(pipeline),
        [](const DisplayAttrsMgrListDesc& mode) static {
            return values::present(mode.m_pAttrs, values::Rhino_error::missing).transform([](const CDisplayPipelineAttributes& attributes) static {
                return std::bit_cast<rasm_rhino_uuid>(attributes.PipelineId());
            });
        },
        values::borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_display_pipelines_reset(uint32_t document) noexcept {
    return values::boundary([document] { return values::document_of(document).transform([](CRhinoDoc& found) static { found.ResetViewPipelines(); }); });
}

}
