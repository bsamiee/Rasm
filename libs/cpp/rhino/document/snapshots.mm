#include "rhino/document/snapshots.h"

#include <magic_enum/magic_enum.hpp>

#include <algorithm>
#include <bit>
#include <concepts>
#include <cstdint>
#include <expected>
#include <flat_set>
#include <functional>
#include <limits>
#include <optional>
#include <ranges>
#include <span>
#include <utility>
#include <vector>

#include "rhino/document/holds.hpp"
#include "rhino/values/arguments.hpp"
#include "rhino/values/boundary.hpp"
#include "rhino/values/buffers.h"
#include "rhino/values/enumerations.hpp"
#include "rhino/values/errors.h"
#include "rhino/values/errors.hpp"
#include "rhino/values/geometry.hpp"
#include "rhino/values/host.hpp"
#include "rhino/values/identities.h"
#include "rhino/values/pixels.h"

namespace rhino::document {

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Snapshot_text {
    ON_wString key;
    std::optional<ON_wString> value;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [LOOKUPS]

auto nonempty_text(const rhino_text& text) -> std::expected<ON_wString, values::Rhino_error> {
    return values::require(text.count != 0U, values::Rhino_error::invalid).and_then([&text] { return values::terminated_text(text); });
}

auto properties_at(std::uint32_t serial) -> std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error> {
    return document_at(serial).transform([](CRhinoDoc& found) static { return std::ref(found.Properties()); });
}

auto saved_as(const ON_wString& name [[clang::lifetimebound]]) {
    return
        [&name](CRhinoDocProperties& properties) { return values::require(properties.SnapshotLookUp(name), values::Rhino_error::missing).transform([&properties] { return std::ref(properties); }); };
}

auto snapshot_at(std::uint32_t serial, const ON_wString& name) -> std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error> {
    return properties_at(serial).and_then(saved_as(name));
}

auto clients_in(const CRhinoDocProperties& properties, const ON_wString& name) -> std::expected<ON_SimpleArray<ON_UUID>, values::Rhino_error> {
    return values::filled(ON_SimpleArray<ON_UUID>{}, values::Rhino_error::declined, [&](ON_SimpleArray<ON_UUID>& clients) { return properties.SnapshotsClients(name, clients); });
}

// --- [CHANGES]

auto clients_of(const rhino_snapshot_restore& stated) -> std::expected<std::optional<ON_SimpleArray<ON_UUID>>, values::Rhino_error> {
    return values::decode_optional(stated.selected_clients ? std::optional<const rhino_snapshot_restore&>{stated} : std::nullopt, [](const rhino_snapshot_restore& held) static {
        return values::elements_of(held.clients, held.count).and_then([](std::span<const rhino_uuid> ids) static { return values::simple_array_of(ids, std::bit_cast<ON_UUID, rhino_uuid>); });
    });
}

auto texts_of(const rhino_snapshot_texts& edits) -> std::expected<std::vector<Snapshot_text>, values::Rhino_error> {
    return values::elements_of(edits.pairs, edits.count).and_then([](std::span<const rhino_text_pair> pairs) static {
        return values::traverse(pairs, [](const rhino_text_pair& pair) static {
            return values::build_from([](ON_wString key, std::optional<ON_wString> value) static { return Snapshot_text{.key = std::move(key), .value = std::move(value)}; },
                nonempty_text(pair.key),
                values::decode_optional(pair.value.units == nullptr ? std::nullopt : std::optional<const rhino_text&>{pair.value}, nonempty_text));
        });
    });
}

auto write_texts(CRhinoDocProperties& properties, const ON_wString& name, std::span<const Snapshot_text> stated, bool replaces) -> std::expected<void, values::Rhino_error> {
    const auto set = [&](const ON_wString& key, const std::optional<ON_wString>& value) {
        return values::require(properties.SnapshotsSetUserString(name, key, value ? value->Array() : nullptr), values::Rhino_error::declined);
    };
    const auto omit = [&] {
        const auto compare = [](const ON_wString& left, const ON_wString& right) static { return left.CompareOrdinal(right, true) < 0; };
        const std::flat_set keys{std::from_range, stated | std::views::transform(&Snapshot_text::key), compare};
        ON_ClassArray<ON_wString> previous;
        properties.SnapshotsGetUserStringKeys(name, previous);
        return values::each(previous | std::views::filter([&keys](const ON_wString& key) { return !keys.contains(key); }), [&set](const ON_wString& key) { return set(key, std::nullopt); });
    };
    return (replaces ? omit() : std::expected<void, values::Rhino_error>{}).and_then([&] { return values::each(stated, [&set](const Snapshot_text& edit) { return set(edit.key, edit.value); }); });
}

auto change_snapshot(const std::expected<std::reference_wrapper<CRhinoDocProperties>, values::Rhino_error>& properties, const ON_wString& name, const rhino_snapshot_change& change)
    -> std::expected<void, values::Rhino_error> {
    const auto accepted = [](bool changed) static { return values::require(changed, values::Rhino_error::declined); };
    const auto on_snapshot = [&](std::invocable<CRhinoDocProperties&> auto act) { return properties.and_then(saved_as(name)).and_then(act); };
    return values::visit_enumerator(change.kind,
        values::Overloaded{
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_save>) {
                return clients_of(change.data.clients).and_then([&](const auto& clients) {
                    return properties.and_then([&](CRhinoDocProperties& held) { return accepted(clients ? held.SaveSnapshot(name, *clients) : held.SaveSnapshot(name)); });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_restore>) {
                const auto& stated = change.data.clients;
                return clients_of(stated).and_then([&](const auto& clients) {
                    return on_snapshot([&](CRhinoDocProperties& held) {
                        return accepted(clients ? held.RestoreSnapshot(name, *clients, !stated.animates, !stated.warns_unsaved) : held.RestoreSnapshot(name, !stated.animates, !stated.warns_unsaved));
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_rename>) {
                return nonempty_text(change.data.renamed).and_then([&](const ON_wString& renamed) {
                    return on_snapshot([&](CRhinoDocProperties& held) {
                        return accepted(!held.SnapshotLookUp(renamed) && (held.RenameSnapshot(name, renamed) || [&] {
                            ON_ClassArray<ON_wString> names;
                            held.SnapshotNames(names);
                            return std::ranges::any_of(names, [&renamed](const ON_wString& stored) { return stored.EqualOrdinal(renamed, false); }) && !held.SnapshotLookUp(name);
                        }()));
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_delete>) { return on_snapshot([&](CRhinoDocProperties& held) { return accepted(held.DeleteSnapshot(name)); }); },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_texts>) {
                const auto& stated = change.data.texts;
                return texts_of(stated).and_then([&](const auto& edits) { return on_snapshot([&](CRhinoDocProperties& held) { return write_texts(held, name, edits, stated.replaces); }); });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_client_data>) {
                const auto& stated = change.data.client_data;
                return values::elements_of(stated.data, stated.length).and_then([&](std::span<const std::uint8_t> bytes) {
                    ON_Buffer buffer;
                    return values::require(buffer.Write(bytes.size(), bytes.data()) == bytes.size(), values::Rhino_error::out_of_memory).and_then([&] {
                        return on_snapshot([&](CRhinoDocProperties& held) { return accepted(held.SnapshotsSetClientData(name, std::bit_cast<ON_UUID>(stated.client), buffer)); });
                    });
                });
            },
            [&](magic_enum::enum_constant<rhino_snapshot_change_kind_client_state>) {
                const auto& stated = change.data.client_state;
                const auto client = std::bit_cast<ON_UUID>(stated.client);
                return on_snapshot([&](CRhinoDocProperties& held) {
                    return accepted(!stated.states_enabled || held.SnapshotsEnableClient(name, client, stated.enabled)).and_then([&] {
                        return accepted(!stated.states_partial || held.SnapshotsEnableClientForPartialRestore(name, client, stated.partial));
                    });
                });
            }
        });
}

// --- [READS]

auto client_rows(const CRhinoDocProperties& properties, const ON_wString& name, values::Text_rows& texts) -> std::expected<std::vector<rhino_snapshot_client>, values::Rhino_error> {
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
            return rhino_snapshot_client{.id = std::bit_cast<rhino_uuid>(id), .name = texts.view(title), .category = texts.view(category), .enabled = enabled, .partial = partial, .reserved = {}};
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

extern "C" rhino_status rhino_snapshot_change_apply(uint32_t document, const rhino_snapshot_change* change) noexcept {
    return values::boundary(
        [document](const rhino_snapshot_change& asked) { return nonempty_text(asked.name).and_then([&](const ON_wString& name) { return change_snapshot(properties_at(document), name, asked); }); },
        values::borrowed(change));
}

extern "C" rhino_status rhino_snapshot_read(uint32_t document, const rhino_snapshot_request* request, rhino_rows rows) noexcept {
    return values::boundary(
        [document](const rhino_rows& receiver, const rhino_snapshot_request& asked) {
            return nonempty_text(asked.name).and_then([&](const ON_wString& name) {
                values::Text_rows texts;
                const auto snapshot = snapshot_at(document, name);
                return values::visit_enumerator(asked.kind,
                    values::Overloaded{
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_clients>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_rows(properties, name, texts); }).transform([&receiver](const auto& clients) {
                                values::deliver(receiver, clients);
                            });
                        },
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_client_data>) {
                            return snapshot.and_then([&](const CRhinoDocProperties& properties) { return client_bytes(properties, name, std::bit_cast<ON_UUID>(asked.client)); })
                                .transform([&receiver](const auto& bytes) { values::deliver(receiver, bytes); });
                        },
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_texts>) {
                            return snapshot.transform([&](const CRhinoDocProperties& properties) {
                                ON_ClassArray<ON_UserString> strings;
                                properties.SnapshotsGetUserStrings(name, strings);
                                values::deliver(receiver, strings | std::views::transform([&texts](const ON_UserString& held) {
                                    return rhino_text_pair{.key = texts.view(held.m_key), .value = texts.view(held.m_string_value)};
                                }) | std::ranges::to<std::vector>());
                            });
                        },
                        [&](magic_enum::enum_constant<rhino_snapshot_read_kind_thumbnail>) {
                            CRhinoDib image;
                            return values::require(valid_size(asked.width, asked.height), values::Rhino_error::out_of_range)
                                .and_then([&snapshot] { return snapshot; })
                                .and_then([&](const CRhinoDocProperties& properties) {
                                    return values::require(properties.SnapshotGetThumbnail(name, ON_2iSize{asked.width, asked.height}, image), values::Rhino_error::missing);
                                })
                                .and_then([&image] { return values::require(valid_size(image.Width(), image.Height()), values::Rhino_error::out_of_range); })
                                .and_then([&image] { return values::pixels_of(image); })
                                .transform([&receiver](const rhino_pixels& pixels) { values::deliver(receiver, std::views::single(pixels)); });
                        }
                    });
            });
        },
        values::receiver_of(rows),
        values::borrowed(request));
}

extern "C" rhino_status rhino_snapshot_camera_read(uint32_t document, rhino_text name, void* viewport) noexcept {
    return values::boundary(
        [document, name](ON_Viewport& camera) {
            return nonempty_text(name).and_then([&](const ON_wString& title) {
                return snapshot_at(document, title).and_then([&](const CRhinoDocProperties& properties) {
                    return values::filled(ON_3dmView{}, values::Rhino_error::missing, [&](ON_3dmView& view) {
                        return properties.SnapshotsGetView(title, view);
                    }).transform([&camera](const ON_3dmView& view) { camera = view.m_vp; });
                });
            });
        },
        values::borrowed(static_cast<ON_Viewport*>(viewport)));
}

}
