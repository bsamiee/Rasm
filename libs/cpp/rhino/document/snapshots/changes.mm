#include "rhino/document/snapshots/changes.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/values/decoding.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/interop.hpp"
#include "rhino/values/outcomes.hpp"
#include "rhino/values/records.h"

namespace rhino::document {

namespace {

// --- [OPERATIONS] ----------------------------------------------------------------------

auto clients_of(const rasm_rhino_snapshot_restore& stated) -> std::expected<std::optional<ON_SimpleArray<ON_UUID>>, values::Rhino_error> {
    return values::decode_optional(stated.selected_clients ? std::optional<const rasm_rhino_snapshot_restore&>{stated} : std::nullopt, [](const rasm_rhino_snapshot_restore& held) static {
        return values::elements_of(held.clients, held.count).and_then([](std::span<const rasm_rhino_uuid> ids) static {
            return values::simple_array_of(ids, std::bit_cast<ON_UUID, rasm_rhino_uuid>);
        });
    });
}

auto user_string_of(const rasm_rhino_text_pair& pair) -> std::expected<ON_UserString, values::Rhino_error> {
    return values::build_from(
        [](const ON_wString& key, const ON_wString& value) static {
            ON_UserString text;
            text.m_key = key;
            text.m_string_value = value;
            return text;
        },
        values::wide_text(pair.key).and_then([](ON_wString key) static { return values::require(key.IsNotEmpty(), values::Rhino_error::invalid).transform([&key] { return std::move(key); }); }),
        values::wide_text(pair.value));
}

auto rename_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const ON_wString& renamed) -> std::expected<void, values::Rhino_error> {
    return values::require(renamed.IsNotEmpty(), values::Rhino_error::invalid)
        .and_then([&] { return values::require(!properties.SnapshotLookUp(renamed), values::Rhino_error::declined); })
        .and_then([&] {
            properties.RenameSnapshot(name, renamed);
            ON_ClassArray<ON_wString> names;
            properties.SnapshotNames(names);
            const bool stored = std::ranges::any_of(names, [&renamed](const ON_wString& held) { return held.EqualOrdinal(renamed, false); });
            return values::require(stored && !properties.SnapshotLookUp(name), values::Rhino_error::declined);
        });
}

auto change_snapshot(CRhinoDoc& found, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, values::Rhino_error> {
    auto& properties = found.Properties();
    const auto accepted = [](bool changed) static { return values::require(changed, values::Rhino_error::declined); };
    return values::require(change.kind == rasm_rhino_snapshot_change_kind_save || properties.SnapshotLookUp(name), values::Rhino_error::missing).and_then([&] {
        return values::visit_enumerator(change.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_save>) {
                    return clients_of(change.data.clients).and_then([&](const auto& clients) { return accepted(clients ? properties.SaveSnapshot(name, *clients) : properties.SaveSnapshot(name)); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_restore>) {
                    const auto& stated = change.data.clients;
                    return clients_of(stated).and_then([&](const auto& clients) {
                        return accepted(
                            clients ? properties.RestoreSnapshot(name, *clients, !stated.animates, !stated.warns_unsaved) : properties.RestoreSnapshot(name, !stated.animates, !stated.warns_unsaved));
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_rename>) {
                    return values::wide_text(change.data.renamed).and_then([&](const ON_wString& renamed) { return rename_snapshot(properties, name, renamed); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_delete>) { return accepted(properties.DeleteSnapshot(name)); },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_texts>) {
                    const auto& texts = change.data.texts;
                    const auto set = [&](const ON_wString& key, const wchar_t* _Nullable value) { return accepted(properties.SnapshotsSetUserString(name, key, value)); };
                    return values::elements_of(texts.pairs, texts.count)
                        .and_then([](std::span<const rasm_rhino_text_pair> pairs) static { return values::traverse(pairs, user_string_of); })
                        .and_then([&](const std::vector<ON_UserString>& stated) {
                            ON_ClassArray<ON_wString> stored;
                            const int listed = texts.replaces ? properties.SnapshotsGetUserStringKeys(name, stored) : 0;
                            const auto omitted = [&stated](const ON_wString& key) {
                                return std::ranges::none_of(stated, [&key](const ON_wString& kept) { return kept.EqualOrdinal(key, true); }, &ON_UserString::m_key);
                            };
                            return values::each(stored | std::views::take(listed) | std::views::filter(omitted), [&set](const ON_wString& key) { return set(key, nullptr); }).and_then([&] {
                                return values::each(stated, [&set](const ON_UserString& text) { return set(text.m_key, text.m_string_value.IsEmpty() ? nullptr : text.m_string_value.Array()); });
                            });
                        });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_client_data>) {
                    const auto& stated = change.data.client_data;
                    return values::elements_of(stated.data, stated.length).and_then([&](std::span<const std::uint8_t> bytes) {
                        ON_Buffer buffer;
                        return values::require(buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                            return accepted(properties.SnapshotsSetClientData(name, std::bit_cast<ON_UUID>(stated.client), buffer));
                        });
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_client_state>) {
                    const auto& stated = change.data.client_state;
                    const auto client = std::bit_cast<ON_UUID>(stated.client);
                    return accepted(!stated.states_enabled || properties.SnapshotsEnableClient(name, client, stated.enabled)).and_then([&] {
                        return accepted(!stated.states_partial || properties.SnapshotsEnableClientForPartialRestore(name, client, stated.partial));
                    });
                }
            });
    });
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_snapshot_change_apply(uint32_t document, const rasm_rhino_snapshot_change* change) noexcept {
    return values::boundary(
        [document](const rasm_rhino_snapshot_change& asked) {
            return values::wide_text(asked.name).and_then([&](const ON_wString& name) {
                return values::require(name.IsNotEmpty(), values::Rhino_error::invalid).and_then([document] { return values::document_of(document); }).and_then([&](CRhinoDoc& found) {
                    return change_snapshot(found, name, asked);
                });
            });
        },
        values::borrowed(change));
}

}
