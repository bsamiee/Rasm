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
    return stated.selected_clients ? values::elements_of(stated.clients, stated.count)
                                         .and_then([](std::span<const rasm_rhino_uuid> ids) static { return values::simple_array_of(ids, std::bit_cast<ON_UUID, rasm_rhino_uuid>); })
                                         .transform([](ON_SimpleArray<ON_UUID> ids) static { return std::optional{std::move(ids)}; })
                                   : std::expected<std::optional<ON_SimpleArray<ON_UUID>>, values::Rhino_error>{};
}

auto key_of(const rasm_rhino_text_pair& pair) -> std::expected<ON_wString, values::Rhino_error> {
    return values::wide_text(pair.key).and_then([](ON_wString key) static { return values::require(key.IsNotEmpty(), values::Rhino_error::invalid).transform([&key] { return std::move(key); }); });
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
    const auto apply = [&] {
        return values::visit_enumerator(change.kind,
            values::Overloaded{
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_save>) {
                    return clients_of(change.data.clients).and_then([&](const auto& clients) { return accepted(clients ? properties.SaveSnapshot(name, *clients) : properties.SaveSnapshot(name)); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_restore>) {
                    const bool skip_animation = !change.data.clients.animates;
                    const bool skip_warning = !change.data.clients.warns_unsaved;
                    return clients_of(change.data.clients).and_then([&](const auto& clients) {
                        return accepted(clients ? properties.RestoreSnapshot(name, *clients, skip_animation, skip_warning) : properties.RestoreSnapshot(name, skip_animation, skip_warning));
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_rename>) {
                    return values::wide_text(change.data.renamed).and_then([&](const ON_wString& renamed) { return rename_snapshot(properties, name, renamed); });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_delete>) { return accepted(properties.DeleteSnapshot(name)); },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_texts>) {
                    return values::elements_of(change.data.texts.pairs, change.data.texts.count).and_then([&](std::span<const rasm_rhino_text_pair> pairs) {
                        return values::build_from(
                            [&](const std::vector<ON_wString>& keys, const std::vector<ON_wString>& entered) {
                                ON_ClassArray<ON_wString> stored;
                                const int listed = change.data.texts.replaces ? properties.SnapshotsGetUserStringKeys(name, stored) : 0;
                                return values::each(stored | std::views::take(listed) | std::views::filter([&keys](const ON_wString& key) {
                                    return std::ranges::none_of(keys, [&key](const ON_wString& kept) { return kept.EqualOrdinal(key, true); });
                                }),
                                    [&](const ON_wString& omitted) { return accepted(properties.SnapshotsSetUserString(name, omitted, nullptr)); })
                                    .and_then([&] {
                                        return values::each(std::views::zip(keys, entered), [&](const auto& entry) {
                                            const auto& [key, value] = entry;
                                            return accepted(properties.SnapshotsSetUserString(name, key, value.IsEmpty() ? nullptr : value.Array()));
                                        });
                                    });
                            },
                            values::traverse(pairs, key_of),
                            values::traverse(pairs, [](const rasm_rhino_text_pair& pair) static { return values::wide_text(pair.value); }));
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_client_data>) {
                    return values::elements_of(change.data.client_data.data, change.data.client_data.length).and_then([&](std::span<const std::uint8_t> bytes) {
                        ON_Buffer buffer;
                        return values::require(buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                            return accepted(properties.SnapshotsSetClientData(name, std::bit_cast<ON_UUID>(change.data.client_data.client), buffer));
                        });
                    });
                },
                [&](magic_enum::enum_constant<rasm_rhino_snapshot_change_kind_client_state>) {
                    const auto client = std::bit_cast<ON_UUID>(change.data.client_state.client);
                    return accepted(!change.data.client_state.states_enabled || properties.SnapshotsEnableClient(name, client, change.data.client_state.enabled)).and_then([&] {
                        return accepted(!change.data.client_state.states_partial || properties.SnapshotsEnableClientForPartialRestore(name, client, change.data.client_state.partial));
                    });
                }
            });
    };
    return values::require(change.kind == rasm_rhino_snapshot_change_kind_save || properties.SnapshotLookUp(name), values::Rhino_error::missing).and_then(apply);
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
