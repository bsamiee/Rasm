#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include <algorithm>
#include <array>
#include <bit>
#include <compare>
#include <concepts>
#include <expected>
#include <map>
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

    auto operator<=>(const Profile_key&) const = default;
};

struct Profile_row {
    Profile_key key;
    ON_wString value;
};

class Mode_profile final : public CRhinoProfileContext {
public:
    explicit Mode_profile(const ON_UUID& id, std::vector<Profile_row> source = {})
        : CRhinoProfileContext{cl_global_current_user}, root_{root_of(id)} {
        std::ranges::for_each(source, [this](Profile_row& row) { rows_.insert_or_assign(std::move(row.key), std::move(row.value)); });
    }

    using CRhinoProfileContext::LoadProfileString;
    using CRhinoProfileContext::SaveProfileString;

    auto GetNewIterator(const wchar_t*) -> CRhinoProfileContextIterator* override { return nullptr; }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const char* value) const -> bool override { return SaveProfileString(section, key, ON_wString{value}.Array()); }

    auto SaveProfileString(const wchar_t* section, const wchar_t* key, const wchar_t* value) const -> bool override {
        return relative(section)
            .transform([&](std::wstring suffix) {
                rows_.insert_or_assign({.section = std::move(suffix), .name = key}, ON_wString{value});
                return true;
            })
            .value_or(false);
    }

    auto LoadProfileString(const wchar_t* section, const wchar_t* key, ON_wString& value) const -> bool override {
        return relative(section)
            .transform([&](std::wstring suffix) {
                const auto held = rows_.find({.section = std::move(suffix), .name = key});
                return held == rows_.end() ? false : [&] {
                    value = held->second;
                    return true;
                }();
            })
            .value_or(false);
    }

    auto read(std::invocable<std::span<const rasm_rhino_mode_row>> auto receive) const -> void {
        const auto text = rows_ | std::views::transform([](const auto& pair) static {
            const auto& [key, value] = pair;
            return std::array{utf16_of(ON_wString{key.section.c_str()}), utf16_of(ON_wString{key.name.c_str()}), utf16_of(value)};
        }) | std::ranges::to<std::vector>();
        const auto rows = text
                          | std::views::transform([](const auto& row) static { return rasm_rhino_mode_row{.section = text_of(row[0]), .key = text_of(row[1]), .value = text_of(row[2])}; })
                          | std::ranges::to<std::vector>();
        receive(rows);
    }

private:
    static auto root_of(const ON_UUID& id) -> std::wstring {
        ON_wString uuid;
        return std::wstring{section_root} + L'\\' + ON_UuidToString(id, uuid);
    }

    auto relative(std::wstring_view section) const -> std::optional<std::wstring> {
        return section == root_                                               ? std::optional{std::wstring{}}
               : section.starts_with(root_) && section[root_.size()] == L'\\' ? std::optional{std::wstring{section.substr(root_.size() + 1U)}}
                                                                              : std::nullopt;
    }

    std::wstring root_;
    mutable std::map<Profile_key, ON_wString> rows_;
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
    const auto send = [context, receive](std::span<const rasm_rhino_mode_row> rows) { receive(context, rows.data(), rows.size()); };
    return boundary(
        [factory, &send](const DisplayAttrsMgrListDesc& source) {
            DisplayAttrsMgrListDesc mode{source};
            return require(factory == 0U || mode.GetBuiltInDefaults(mode), Refusal::missing)
                .and_then([&] { return present(mode.m_pAttrs, Refusal::missing); })
                .and_then([&](const CDisplayPipelineAttributes& attrs) {
                    Mode_profile profile{attrs.Id()};
                    return require(mode.SaveProfile(section_root, profile), Refusal::declined).transform([&] { profile.read(send); });
                });
        },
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
