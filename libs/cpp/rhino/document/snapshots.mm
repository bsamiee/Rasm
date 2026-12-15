#include "rhino/document/snapshots.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <cstdint>
#include <expected>
#include <functional>
#include <limits>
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

// --- [LOOKUPS]

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error> {
    return values::document_of(serial).and_then([&name](CRhinoDoc& found) {
        auto& properties = found.Properties();
        return values::require(!name.IsEmpty() && properties.SnapshotLookUp(name), values::Rhino_error::missing).transform([&properties] { return std::ref(properties); });
    });
}

auto clients_in(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<ON_SimpleArray<ON_UUID>, values::Rhino_error> {
    return values::filled(ON_SimpleArray<ON_UUID>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_UUID>& clients) { return properties.SnapshotsClients(name, clients); });
}

// --- [CHANGES]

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

auto change_snapshot(CRhinoDocProperties& properties, const ON_wString& name, const rasm_rhino_snapshot_change& change) -> std::expected<void, values::Rhino_error> {
    const auto accepted = [](bool changed) static { return values::require(changed, values::Rhino_error::declined); };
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
}

// --- [READS]

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, values::Text_rows& texts) -> std::expected<std::vector<rasm_rhino_snapshot_client>, values::Rhino_error> {
    return clients_in(properties, name).transform([&](const ON_SimpleArray<ON_UUID>& clients) {
        return clients | std::views::transform([&](const ON_UUID& id) {
            ON_wString title;
            ON_wString category;
            bool enabled = false;
            bool partial = false;
            properties.SnapshotsClientName(id, title);
            properties.SnapshotsClientCategory(id, category);
            properties.SnapshotsIsClientEnabled(name, id, enabled);
            properties.SnapshotsIsClientEnabledForPartialRestore(name, id, partial);
            return rasm_rhino_snapshot_client{
                .id = std::bit_cast<rasm_rhino_uuid>(id), .name = texts.view(title), .category = texts.view(category), .enabled = enabled, .partial = partial, .reserved = {}
            };
        }) | std::ranges::to<std::vector>();
    });
}

auto client_bytes(const CRhinoDocProperties& properties, const ON_wString& name, const ON_UUID& client) -> std::expected<std::vector<std::uint8_t>, values::Rhino_error> {
    ON_Buffer buffer;
    return clients_in(properties, name)
        .and_then([&client](const ON_SimpleArray<ON_UUID>& clients) { return values::require(std::ranges::contains(clients, client), values::Rhino_error::missing); })
        .and_then([&] { return values::require(properties.SnapshotsClientData(name, client, buffer), values::Rhino_error::declined); })
        .and_then([&buffer] {
            return values::filled(std::vector<std::uint8_t>(buffer.Size()), values::Rhino_error::declined, [&buffer](std::vector<std::uint8_t>& bytes) {
                return buffer.SeekFromStart(0) && buffer.Read(bytes.size(), bytes.data()) == bytes.size();
            });
        });
}

constexpr auto valid_size(long width, long height) noexcept -> bool { return width > 0 && height > 0 && width <= std::numeric_limits<std::int32_t>::max() / height; }

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" rasm_rhino_status rasm_rhino_snapshot_change_apply(uint32_t document, const rasm_rhino_snapshot_change* change) noexcept {
    return values::boundary(
        [document](const rasm_rhino_snapshot_change& asked) {
            return values::wide_text(asked.name).and_then([&](const ON_wString& name) {
                return values::require(name.IsNotEmpty(), values::Rhino_error::invalid)
                    .and_then([&] {
                        return asked.kind == rasm_rhino_snapshot_change_kind_save ? values::document_of(document).transform([](CRhinoDoc& found) static { return std::ref(found.Properties()); })
                                                                                  : snapshot_at(document, name);
                    })
                    .and_then([&](CRhinoDocProperties& properties) { return change_snapshot(properties, name, asked); });
            });
        },
        values::borrowed(change));
}

extern "C" rasm_rhino_status rasm_rhino_snapshot_read(uint32_t document, const rasm_rhino_snapshot_request* request, rasm_rhino_rows rows) noexcept {
    return values::boundary(
        [document, rows](const auto&, const rasm_rhino_snapshot_request& asked) {
            return values::wide_text(asked.name).and_then([&](const ON_wString& name) {
                values::Text_rows texts;
                const auto snapshot = snapshot_at(document, name);
                return values::visit_enumerator(asked.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_clients>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, name, texts); }).transform([&rows](const auto& clients) {
                                values::deliver(rows, clients);
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_client_data>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_bytes(properties, name, std::bit_cast<ON_UUID>(asked.client)); })
                                .transform([&rows](const auto& bytes) { values::deliver(rows, bytes); });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_texts>) {
                            return snapshot.transform([&](const CRhinoDocProperties& properties) {
                                ON_ClassArray<ON_UserString> strings;
                                properties.SnapshotsGetUserStrings(name, strings);
                                values::deliver(rows, strings | std::views::transform([&texts](const ON_UserString& held) {
                                    return rasm_rhino_text_pair{.key = texts.view(held.m_key), .value = texts.view(held.m_string_value)};
                                }) | std::ranges::to<std::vector>());
                            });
                        },
                        [&](magic_enum::enum_constant<rasm_rhino_snapshot_read_kind_thumbnail>) {
                            CRhinoDib image;
                            return values::require(valid_size(asked.width, asked.height), values::Rhino_error::out_of_range)
                                .and_then([&snapshot] { return snapshot; })
                                .and_then([&](const CRhinoDocProperties& properties) {
                                    return values::require(properties.SnapshotGetThumbnail(name, ON_2iSize{asked.width, asked.height}, image), values::Rhino_error::missing);
                                })
                                .and_then([&image] { return values::require(valid_size(image.Width(), image.Height()), values::Rhino_error::out_of_range); })
                                .and_then([&image] { return values::pixels_of(image); })
                                .transform([&rows](const rasm_rhino_pixels& pixels) { values::deliver(rows, std::views::single(pixels)); });
                        }
                    });
            });
        },
        values::borrowed(rows.receive),
        values::borrowed(request));
}

extern "C" rasm_rhino_status rasm_rhino_snapshot_camera_read(uint32_t document, rasm_rhino_text name, void* viewport) noexcept {
    return values::boundary(
        [document, name](ON_Viewport& camera) {
            return values::wide_text(name).and_then([&](const ON_wString& named) {
                return snapshot_at(document, named).and_then([&](const CRhinoDocProperties& properties) {
                    return values::filled(ON_3dmView{}, values::Rhino_error::missing, [&](ON_3dmView& view) {
                        return properties.SnapshotsGetView(named, view);
                    }).transform([&camera](const ON_3dmView& view) { camera = view.m_vp; });
                });
            });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

}
