#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <concepts>
#include <expected>
#include <flat_map>
#include <optional>
#include <ranges>
#include <span>
#include <string>
#include <string_view>
#include <utility>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/document/text.hpp"

namespace rasm::rhino::document {

namespace {

// --- [CONSTANTS] -----------------------------------------------------------------------

constexpr auto* section_root = L"DisplayMode";

// --- [MODELS] --------------------------------------------------------------------------

struct Profile_key {
    std::wstring section;
    std::wstring name;
};

struct Profile_name {
    std::wstring_view section;
    std::wstring_view name;
};

struct Profile_order {
    using is_transparent = void;

    static auto operator()(const auto& left, const auto& right) noexcept -> bool {
        const auto order = std::wstring_view{left.section} <=> std::wstring_view{right.section};
        return order == 0 ? std::wstring_view{left.name} < std::wstring_view{right.name} : order < 0;
    }
};

struct Profile_row {
    Profile_key key;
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
        const auto name = name_of(section, key);
        std::ranges::for_each(name, [&](const Profile_name& held) {
            rows_.insert_or_assign(rows_.lower_bound(held), Profile_key{.section = std::wstring{held.section}, .name = std::wstring{held.name}}, ON_wString{value});
        });
        return name.has_value();
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        const auto held = name_of(section, key).and_then([this](const Profile_name& name) {
            const auto found = rows_.find(name);
            return borrowed(found == rows_.end() ? nullptr : &found->second);
        });
        std::ranges::for_each(held, [&value](const ON_wString& text) { value = text; });
        return held.has_value();
    }

    auto read(std::invocable<std::span<const rasm_rhino_mode_row>> auto receive) const -> void {
        Text_pool pool;
        const auto slices = rows_ | std::views::transform([&pool](const auto& pair) {
            const auto& [key, value] = pair;
            return std::array{pool.add(key.section), pool.add(key.name), pool.add(value)};
        }) | std::ranges::to<std::vector>();
        const auto rows = slices | std::views::transform([&pool](const auto& row) {
            const auto& [section, name, value] = row;
            return rasm_rhino_mode_row{.section = pool.text_of(section), .key = pool.text_of(name), .value = pool.text_of(value)};
        }) | std::ranges::to<std::vector>();
        receive(rows);
    }

private:
    static auto root_of(const ON_UUID& id) -> std::wstring {
        ON_wString uuid;
        return std::wstring{section_root} + L'\\' + ON_UuidToString(id, uuid);
    }

    auto name_of(const wchar_t* section, const wchar_t* key) const -> std::optional<Profile_name> {
        const std::wstring_view path{section == nullptr ? L"" : section};
        const bool rooted = key != nullptr && path.starts_with(root_);
        const auto suffix = path.substr(rooted ? root_.size() : 0U);
        return rooted && (suffix.empty() || suffix.front() == L'\\') ? std::optional{Profile_name{.section = suffix.substr(suffix.empty() ? 0U : 1U), .name = key}} : std::nullopt;
    }

    std::wstring root_;
    mutable std::flat_map<Profile_key, ON_wString, Profile_order> rows_;
};

auto row_of(const rasm_rhino_mode_row& row) -> std::expected<Profile_row, Refusal> {
    return build_from(
        [](const ON_wString& section, const ON_wString& key, ON_wString value) static { return Profile_row{.key = {.section = section.Array(), .name = key.Array()}, .value = std::move(value)}; },
        wide_of(row.section),
        wide_of(row.key),
        wide_of(row.value));
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_document_display_mode_rows_read(
    const void* description, uint8_t factory, void* context, void (*receive)(void*, const rasm_rhino_mode_row* _Nullable, size_t)) noexcept {
    return boundary(
        [=](auto& deliver, const DisplayAttrsMgrListDesc& source) {
            DisplayAttrsMgrListDesc mode{source};
            return require(factory == 0U || mode.GetBuiltInDefaults(mode), Refusal::missing)
                .and_then([&] { return present(mode.m_pAttrs, Refusal::missing); })
                .and_then([&](const CDisplayPipelineAttributes& attrs) {
                    Mode_profile profile{attrs.Id()};
                    return require(mode.SaveProfile(section_root, profile), Refusal::declined).transform([&] {
                        profile.read([&](std::span<const rasm_rhino_mode_row> rows) { deliver(context, rows.data(), rows.size()); });
                    });
                });
        },
        borrowed(receive),
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_document_display_mode_rows_write(void* description, const rasm_rhino_mode_row* _Nullable rows, size_t count) noexcept {
    return boundary(
        [=](DisplayAttrsMgrListDesc& mode) {
            return present(mode.m_pAttrs, Refusal::missing).and_then([&](const CDisplayPipelineAttributes& attrs) {
                return elements_of(rows, count).and_then([](std::span<const rasm_rhino_mode_row> taken) static { return decode_each(taken, row_of); }).transform([&](std::vector<Profile_row> decoded) {
                    const DisplayAttrsMgrListDesc defaults{mode};
                    Mode_profile profile{attrs.Id(), std::move(decoded)};
                    mode.LoadProfile(section_root, profile, defaults);
                });
            });
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_document_display_mode_identity(void* description, rasm_rhino_uuid id, uint8_t persistent) noexcept {
    return boundary(
        [=](DisplayAttrsMgrListDesc& mode) {
            return present(mode.m_pAttrs, Refusal::missing).transform([&](CDisplayPipelineAttributes& attributes) {
                attributes.SetUuid(std::bit_cast<ON_UUID>(id));
                mode.m_bProfilePersistent = persistent != 0U;
            });
        },
        borrowed(static_cast<DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_document_display_mode_pipeline(const void* description, rasm_rhino_uuid* pipeline) noexcept {
    return boundary(
        borrowed(pipeline),
        [](const DisplayAttrsMgrListDesc& mode) static {
            return present(mode.m_pAttrs, Refusal::missing).transform([](const CDisplayPipelineAttributes& attributes) static { return std::bit_cast<rasm_rhino_uuid>(attributes.PipelineId()); });
        },
        borrowed(static_cast<const DisplayAttrsMgrListDesc*>(description)));
}

extern "C" rasm_rhino_status rasm_rhino_document_display_mode_reset_pipelines(uint32_t document) noexcept {
    return boundary([document] { return document_of(document).transform([](CRhinoDoc& found) static { found.ResetViewPipelines(); }); });
}

}
